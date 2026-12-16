#!/usr/bin/env sh
set -eu

SCREENSHOT_DIR="app/build/verification-screenshots"
mkdir -p "$SCREENSHOT_DIR"

WEB_SERVER_PID=""
cleanup_web_server() {
  if [ -n "$WEB_SERVER_PID" ]; then
    kill "$WEB_SERVER_PID" 2>/dev/null || true
    wait "$WEB_SERVER_PID" 2>/dev/null || true
    WEB_SERVER_PID=""
  fi
}
trap cleanup_web_server EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

rm -f web/.data/sync-state.json
node web/server.js > "$SCREENSHOT_DIR/web-server.log" 2>&1 &
WEB_SERVER_PID=$!

server_ready=0
for attempt in $(seq 1 30); do
  if curl -fsS http://127.0.0.1:8787/api/health > "$SCREENSHOT_DIR/web-health.json"; then
    server_ready=1
    break
  fi
  if ! kill -0 "$WEB_SERVER_PID" 2>/dev/null; then
    break
  fi
  sleep 1
done
if [ "$server_ready" != 1 ]; then
  echo "Local web server did not become healthy" >&2
  tail -n 100 "$SCREENSHOT_DIR/web-server.log" >&2 || true
  exit 1
fi

wait_for_server_task() {
  expected_title="$1"
  output_file="$2"
  python3 - "$expected_title" "$output_file" <<'PY'
import json
import sys
import time
import urllib.error
import urllib.request

expected_title, output_file = sys.argv[1:]
last_error = None
for _ in range(30):
    try:
        with urllib.request.urlopen("http://127.0.0.1:8787/api/state", timeout=2) as response:
            body = response.read().decode("utf-8")
        state = json.loads(body)
        with open(output_file, "w", encoding="utf-8") as destination:
            json.dump(state, destination, indent=2)
            destination.write("\n")
        if any(task.get("title") == expected_title for task in state.get("tasks", [])):
            raise SystemExit(0)
        last_error = f"task {expected_title!r} was absent"
    except (OSError, ValueError, urllib.error.URLError) as error:
        last_error = str(error)
    time.sleep(1)
raise AssertionError(f"Timed out waiting for server task {expected_title!r}: {last_error}")
PY
}

tap_ui_label() {
  remote_dump="$1"
  local_dump="$2"
  label="$3"
  adb shell uiautomator dump "$remote_dump" >/dev/null
  adb pull "$remote_dump" "$local_dump" >/dev/null
  python3 - "$local_dump" "$label" "$SCREENSHOT_DIR/ui-target-center.txt" "${4:-exact}" <<'PY'
import re
import sys
import xml.etree.ElementTree as ET

dump_file, label, output_file, match_mode = sys.argv[1:]
root = ET.parse(dump_file).getroot()
def matches(item):
    values = (item.attrib.get("text", ""), item.attrib.get("content-desc", ""))
    return any(value.casefold().startswith(label.casefold()) for value in values) if match_mode == "prefix" else label.casefold() in {value.casefold() for value in values}
node = next((item for item in root.iter("node") if matches(item)), None)
if node is None:
    visible = sorted({value for item in root.iter("node")
                      for value in (item.attrib.get("text", ""), item.attrib.get("content-desc", ""))
                      if value})
    raise AssertionError(f"Could not find UI label {label!r}; visible labels: {visible!r}")
x1, y1, x2, y2 = map(int, re.findall(r"\d+", node.attrib["bounds"]))
with open(output_file, "w", encoding="utf-8") as destination:
    destination.write(f"{(x1 + x2) // 2} {(y1 + y2) // 2}\n")
PY
  read target_x target_y < "$SCREENSHOT_DIR/ui-target-center.txt"
  adb shell input tap "$target_x" "$target_y"
}

snapshot_ui() {
  adb shell uiautomator dump "/sdcard/$1.xml" >/dev/null
  adb pull "/sdcard/$1.xml" "$SCREENSHOT_DIR/$1.xml" >/dev/null
}

assert_ui_labels() {
  snapshot_ui "$1"
  python3 - "$SCREENSHOT_DIR/$1.xml" "$@" <<'PY'
import sys
import xml.etree.ElementTree as ET

path, _, *expected = sys.argv[1:]
root = ET.parse(path).getroot()
labels = {value for node in root.iter("node")
          for value in (node.attrib.get("text", ""), node.attrib.get("content-desc", "")) if value}
for label in expected:
    assert label in labels, f"Expected {label!r}; visible labels: {sorted(labels)!r}"
PY
}

assert_unchanged_ui_texts() {
  python3 - "$SCREENSHOT_DIR/$1.xml" "$SCREENSHOT_DIR/$2.xml" <<'PY'
import sys
import xml.etree.ElementTree as ET

def labels(path):
    return {value for node in ET.parse(path).getroot().iter("node")
            for value in (node.attrib.get("text", ""), node.attrib.get("content-desc", "")) if value}
before, after = map(labels, sys.argv[1:])
assert before == after, f"Cancelling the picker changed the draft: removed={before-after!r}, added={after-before!r}"
PY
}

# No image library is needed: decode Android's RGB/RGBA screencaps and verify
# that night mode does not leave a white sheet/dialog on a darkened background.
assert_screen_palette() {
  python3 - "$1" "$2" <<'PY'
import struct
import sys
import zlib

path, theme = sys.argv[1:]
data = open(path, "rb").read()
assert data[:8] == b"\x89PNG\r\n\x1a\n", "Screenshot is not a PNG"
offset, compressed = 8, bytearray()
while offset < len(data):
    size = struct.unpack(">I", data[offset:offset + 4])[0]
    kind = data[offset + 4:offset + 8]
    payload = data[offset + 8:offset + 8 + size]
    if kind == b"IHDR":
        width, height, depth, color, _, _, interlace = struct.unpack(">IIBBBBB", payload)
    elif kind == b"IDAT":
        compressed.extend(payload)
    offset += size + 12
assert depth == 8 and color in (2, 6) and interlace == 0, "Unsupported screencap encoding"
channels = 4 if color == 6 else 3
stride = width * channels
raw = zlib.decompress(compressed)
previous = bytearray(stride)
dark = bright = total = 0
for y in range(height):
    start = y * (stride + 1)
    filtering = raw[start]
    row = bytearray(raw[start + 1:start + 1 + stride])
    for x in range(stride):
        left = row[x - channels] if x >= channels else 0
        above = previous[x]
        upper_left = previous[x - channels] if x >= channels else 0
        if filtering == 1:
            predictor = left
        elif filtering == 2:
            predictor = above
        elif filtering == 3:
            predictor = (left + above) // 2
        elif filtering == 4:
            estimate = left + above - upper_left
            distances = (abs(estimate - left), abs(estimate - above), abs(estimate - upper_left))
            predictor = (left, above, upper_left)[distances.index(min(distances))]
        else:
            assert filtering == 0, f"Unknown PNG filter {filtering}"
            predictor = 0
        row[x] = (row[x] + predictor) & 255
    if height // 20 < y < height * 19 // 20 and y % 4 == 0:
        for x in range(width // 20, width * 19 // 20, 4):
            rgb = row[x * channels:x * channels + 3]
            dark += max(rgb) < 100
            bright += min(rgb) > 180
            total += 1
    previous = row
fraction_dark, fraction_bright = dark / total, bright / total
print(f"{path}: dark={fraction_dark:.1%}, bright={fraction_bright:.1%}, expected={theme}")
if theme == "night":
    assert fraction_dark > .80 and fraction_bright < .10, "Night screen contains an unthemed light surface"
else:
    assert fraction_bright > .60, "Day screen did not restore a light surface"
PY
}

capture_palette() {
  adb exec-out screencap -p > "$SCREENSHOT_DIR/$1.png"
  assert_screen_palette "$SCREENSHOT_DIR/$1.png" "$2"
}

adb wait-for-device
until adb shell service check package | grep -q found; do
  sleep 5
done
until adb shell service check settings | grep -q found; do
  sleep 5
done

install_ok=0
for attempt in 1 2 3; do
  if adb install -r app/build/outputs/apk/debug/app-debug.apk; then
    install_ok=1
    break
  fi
  sleep 10
done
test "$install_ok" = 1

cat > /tmp/priority-todo-legacy-prefs.xml <<'EOF'
<?xml version='1.0' encoding='utf-8' standalone='yes' ?>
<map>
    <string name="tasks">[{&quot;id&quot;:&quot;ci-legacy-task&quot;,&quot;title&quot;:&quot;Legacy_low_priority_task&quot;,&quot;notes&quot;:&quot;Migration fixture&quot;,&quot;impact&quot;:&quot;L&quot;,&quot;effort&quot;:&quot;H&quot;,&quot;dependency&quot;:&quot;None&quot;,&quot;category&quot;:&quot;Legacy_list&quot;,&quot;urgent&quot;:false,&quot;quickTask&quot;:false,&quot;snoozed&quot;:false,&quot;recurringMit&quot;:false,&quot;completed&quot;:false,&quot;createdAt&quot;:1700000000000,&quot;updatedAt&quot;:1700000000000,&quot;reminderAt&quot;:0,&quot;reminderRepeatUnit&quot;:&quot;none&quot;,&quot;reminderRepeatEvery&quot;:1}]</string>
    <string name="categories">[&quot;Legacy_list&quot;]</string>
</map>
EOF
adb shell run-as com.tj90.prioritytodo mkdir -p shared_prefs
adb shell "run-as com.tj90.prioritytodo sh -c 'cat > shared_prefs/priority_todo_store.xml'" \
  < /tmp/priority-todo-legacy-prefs.xml
adb shell run-as com.tj90.prioritytodo chmod 600 shared_prefs/priority_todo_store.xml

adb shell settings put system font_scale 1.3
adb shell wm size 720x1280
adb shell wm density 320
adb shell am start -W -n com.tj90.prioritytodo/.MainActivity
sleep 3
adb exec-out screencap -p > "$SCREENSHOT_DIR/01-launch-home.png"
adb shell uiautomator dump /sdcard/window-launch.xml
adb pull /sdcard/window-launch.xml "$SCREENSHOT_DIR/window-launch.xml"

set +e
python3 - <<'PY'
import re
import xml.etree.ElementTree as ET

SCREENSHOT_DIR = "app/build/verification-screenshots"

def center(bounds):
    x1, y1, x2, y2 = map(int, re.findall(r"\d+", bounds))
    return (x1 + x2) // 2, (y1 + y2) // 2

def text_of(node):
    return node.attrib.get("text", "") or node.attrib.get("content-desc", "")

root = ET.parse(f"{SCREENSHOT_DIR}/window-launch.xml").getroot()
got_it = next((node for node in root.iter("node") if text_of(node).upper() == "GOT IT"), None)
if got_it is not None:
    x, y = center(got_it.attrib["bounds"])
    with open(f"{SCREENSHOT_DIR}/onboarding-got-it-center.txt", "w") as f:
        f.write(f"{x} {y}\n")
    raise SystemExit(2)
add = next(node for node in root.iter("node") if text_of(node) in {"+ Add", "Add task"})
x, y = center(add.attrib["bounds"])
with open(f"{SCREENSHOT_DIR}/add-affordance-center.txt", "w") as f:
    f.write(f"{x} {y}\n")
PY
launch_lookup_status="$?"
set -e
case "$launch_lookup_status" in
  0) ;;
  2)
    read got_it_x got_it_y < "$SCREENSHOT_DIR/onboarding-got-it-center.txt"
    adb shell input tap "$got_it_x" "$got_it_y"
    sleep 1
    adb exec-out screencap -p > "$SCREENSHOT_DIR/01b-launch-home-after-onboarding.png"
    adb shell uiautomator dump /sdcard/window-launch.xml
    adb pull /sdcard/window-launch.xml "$SCREENSHOT_DIR/window-launch.xml"
    python3 - <<'PY'
import re
import xml.etree.ElementTree as ET

SCREENSHOT_DIR = "app/build/verification-screenshots"

def center(bounds):
    x1, y1, x2, y2 = map(int, re.findall(r"\d+", bounds))
    return (x1 + x2) // 2, (y1 + y2) // 2

def text_of(node):
    return node.attrib.get("text", "") or node.attrib.get("content-desc", "")

root = ET.parse(f"{SCREENSHOT_DIR}/window-launch.xml").getroot()
add = next(node for node in root.iter("node") if text_of(node) in {"+ Add", "Add task"})
x, y = center(add.attrib["bounds"])
with open(f"{SCREENSHOT_DIR}/add-affordance-center.txt", "w") as f:
    f.write(f"{x} {y}\n")
PY
    ;;
  *) exit 1 ;;
esac

python3 - <<'PY'
import xml.etree.ElementTree as ET

SCREENSHOT_DIR = "app/build/verification-screenshots"
root = ET.parse(f"{SCREENSHOT_DIR}/window-launch.xml").getroot()
labels = {value for node in root.iter("node")
          for value in (node.attrib.get("text", ""), node.attrib.get("content-desc", ""))
          if value}
for expected in ("Legacy_low_priority_task",):
    if expected not in labels:
        raise AssertionError(f"Legacy migration did not render {expected!r}; found {sorted(labels)!r}")
PY

# Lists can be outside the small horizontal dock; verify migration through its picker.
tap_ui_label /sdcard/window-migration-lists-anchor.xml "$SCREENSHOT_DIR/window-migration-lists-anchor.xml" "Choose list"
sleep 1
assert_ui_labels window-migration-lists "Legacy_list"
adb shell input keyevent KEYCODE_BACK
sleep 1

migration_written=0
for attempt in $(seq 1 10); do
  if adb shell run-as com.tj90.prioritytodo cat shared_prefs/priority_todo_store.xml \
      | grep -q 'category_states_v1'; then
    migration_written=1
    break
  fi
  sleep 1
done
if [ "$migration_written" != 1 ]; then
  echo "Legacy category migration was not persisted before restart" >&2
  exit 1
fi

adb shell am force-stop com.tj90.prioritytodo
adb shell am start -W -n com.tj90.prioritytodo/.MainActivity >/dev/null
sleep 2
adb shell uiautomator dump /sdcard/window-migration-restart.xml >/dev/null
adb pull /sdcard/window-migration-restart.xml "$SCREENSHOT_DIR/window-migration-restart.xml" >/dev/null
adb shell run-as com.tj90.prioritytodo cat shared_prefs/priority_todo_store.xml \
  > "$SCREENSHOT_DIR/migrated-shared-prefs.xml"

python3 - <<'PY'
import xml.etree.ElementTree as ET

SCREENSHOT_DIR = "app/build/verification-screenshots"
root = ET.parse(f"{SCREENSHOT_DIR}/window-migration-restart.xml").getroot()
labels = {value for node in root.iter("node")
          for value in (node.attrib.get("text", ""), node.attrib.get("content-desc", ""))
          if value}
for expected in ("Legacy_low_priority_task",):
    if expected not in labels:
        raise AssertionError(f"Migrated value disappeared after restart: {expected!r}")

prefs = ET.parse(f"{SCREENSHOT_DIR}/migrated-shared-prefs.xml").getroot()
if not any(node.attrib.get("name") == "category_states_v1" for node in prefs):
    raise AssertionError("Legacy list migration did not persist category_states_v1")
PY

tap_ui_label /sdcard/window-restart-lists-anchor.xml "$SCREENSHOT_DIR/window-restart-lists-anchor.xml" "Choose list"
sleep 1
assert_ui_labels window-restart-lists "Legacy_list"
adb shell input keyevent KEYCODE_BACK
sleep 1

# Verify the overflow exposes sync setup and manual sync, then configure the emulator endpoint.
python3 - <<'PY'
import re
import xml.etree.ElementTree as ET

SCREENSHOT_DIR = "app/build/verification-screenshots"

def center(bounds):
    x1, y1, x2, y2 = map(int, re.findall(r"\d+", bounds))
    return (x1 + x2) // 2, (y1 + y2) // 2

root = ET.parse(f"{SCREENSHOT_DIR}/window-launch.xml").getroot()
more = next(node for node in root.iter("node")
            if node.attrib.get("content-desc") == "More options")
x, y = center(more.attrib["bounds"])
with open(f"{SCREENSHOT_DIR}/more-options-center.txt", "w") as f:
    f.write(f"{x} {y}\n")
PY

read more_x more_y < "$SCREENSHOT_DIR/more-options-center.txt"
adb shell input tap "$more_x" "$more_y"
sleep 1
adb shell uiautomator dump /sdcard/window-overflow.xml
adb pull /sdcard/window-overflow.xml "$SCREENSHOT_DIR/window-overflow.xml"

python3 - <<'PY'
import xml.etree.ElementTree as ET

SCREENSHOT_DIR = "app/build/verification-screenshots"
root = ET.parse(f"{SCREENSHOT_DIR}/window-overflow.xml").getroot()
labels = {
    value
    for node in root.iter("node")
    for value in (node.attrib.get("text", ""), node.attrib.get("content-desc", ""))
    if value
}
for expected in ("Sync with web", "Sync now"):
    if expected not in labels:
        raise AssertionError(f"Overflow missing {expected!r}; found {sorted(labels)!r}")
PY

tap_ui_label /sdcard/window-overflow.xml "$SCREENSHOT_DIR/window-overflow.xml" "Sync with web"
sleep 1
adb shell uiautomator dump /sdcard/window-sync-setup.xml >/dev/null
adb pull /sdcard/window-sync-setup.xml "$SCREENSHOT_DIR/window-sync-setup.xml" >/dev/null

python3 - <<'PY'
import re
import xml.etree.ElementTree as ET

SCREENSHOT_DIR = "app/build/verification-screenshots"
root = ET.parse(f"{SCREENSHOT_DIR}/window-sync-setup.xml").getroot()
edits = [node for node in root.iter("node")
         if node.attrib.get("class") == "android.widget.EditText"]
if len(edits) != 3:
    raise AssertionError(f"Sync setup should expose URL, Client ID, and Client Secret; found {len(edits)} fields")
endpoint = edits[0]
if endpoint is None or endpoint.attrib.get("text") != "http://10.0.2.2:8787":
    raise AssertionError(f"Sync endpoint was not prefilled correctly: {None if endpoint is None else endpoint.attrib.get('text')!r}")
save = next((node for node in root.iter("node")
             if node.attrib.get("text", "").upper() == "SAVE"), None)
if save is None:
    raise AssertionError("Sync setup dialog did not expose Save")
x1, y1, x2, y2 = map(int, re.findall(r"\d+", save.attrib["bounds"]))
with open(f"{SCREENSHOT_DIR}/sync-save-center.txt", "w", encoding="utf-8") as destination:
    destination.write(f"{(x1 + x2) // 2} {(y1 + y2) // 2}\n")
PY

read sync_save_x sync_save_y < "$SCREENSHOT_DIR/sync-save-center.txt"
adb shell input tap "$sync_save_x" "$sync_save_y"
wait_for_server_task "Legacy_low_priority_task" "$SCREENSHOT_DIR/server-state-after-legacy-sync.json"

python3 - <<'PY'
import json

with open("app/build/verification-screenshots/server-state-after-legacy-sync.json", encoding="utf-8") as source:
    state = json.load(source)
legacy = next((task for task in state["tasks"] if task.get("id") == "ci-legacy-task"), None)
if legacy is None or legacy.get("title") != "Legacy_low_priority_task" or legacy.get("category") != "Legacy_list":
    raise AssertionError(f"GET /api/state did not contain the migrated legacy task: {legacy!r}")
category = next((value for value in state["categories"] if value.get("name") == "Legacy_list"), None)
if category is None or category.get("updatedAt", 0) <= category.get("deletedAt", 0):
    raise AssertionError(f"GET /api/state did not contain the active migrated list: {category!r}")
PY

read add_x add_y < "$SCREENSHOT_DIR/add-affordance-center.txt"
adb shell input tap "$add_x" "$add_y"
sleep 2
adb shell input keyevent KEYCODE_BACK || true
sleep 1
adb exec-out screencap -p > "$SCREENSHOT_DIR/02-add-panel.png"
adb shell uiautomator dump /sdcard/window-add-panel.xml
adb pull /sdcard/window-add-panel.xml "$SCREENSHOT_DIR/window-add-panel.xml"

python3 - <<'PY'
import re
import xml.etree.ElementTree as ET

SCREENSHOT_DIR = "app/build/verification-screenshots"

def parse_bounds(bounds):
    return list(map(int, re.findall(r"\d+", bounds)))

def center(bounds):
    x1, y1, x2, y2 = parse_bounds(bounds)
    return (x1 + x2) // 2, (y1 + y2) // 2

root = ET.parse(f"{SCREENSHOT_DIR}/window-add-panel.xml").getroot()
edit = next(node for node in root.iter("node") if node.attrib.get("class") == "android.widget.EditText")
x, y = center(edit.attrib["bounds"])
with open(f"{SCREENSHOT_DIR}/title-input-center.txt", "w") as f:
    f.write(f"{x} {y}\n")
clock = next((node for node in root.iter("node")
              if node.attrib.get("content-desc") == "Set reminder"), None)
if clock is None:
    raise AssertionError("New-task sheet must expose the compact reminder clock")
if any(node.attrib.get("content-desc") == "Repeats every" for node in root.iter("node")):
    raise AssertionError("Recurrence controls should stay collapsed until a reminder is set")
list_pill = next(node for node in root.iter("node")
                 if node.attrib.get("content-desc", "").startswith("List: No list"))
x, y = center(list_pill.attrib["bounds"])
with open(f"{SCREENSHOT_DIR}/initial-list-pill-center.txt", "w") as f:
    f.write(f"{x} {y}\n")
PY

# Adjust opens a panel in the keyboard's place: its controls must be thumb-sized and in the lower half.
tap_ui_label /sdcard/window-adjust-closed.xml "$SCREENSHOT_DIR/window-adjust-closed.xml" "Adjust"
sleep 1
adb exec-out screencap -p > "$SCREENSHOT_DIR/02a-adjust-panel.png"
snapshot_ui window-adjust-open
python3 - <<'PY'
import re
import xml.etree.ElementTree as ET

root = ET.parse("app/build/verification-screenshots/window-adjust-open.xml").getroot()
def bounds(node):
    return list(map(int, re.findall(r"\d+", node.attrib["bounds"])))
by_label = {}
for node in root.iter("node"):
    for value in (node.attrib.get("content-desc", ""), node.attrib.get("text", "")):
        if value:
            by_label.setdefault(value, node)
screen_height = max(bounds(node)[3] for node in root.iter("node"))
if not any(label.startswith("Assumed:") for label in by_label) or "Done" not in by_label:
    raise AssertionError(f"Adjust panel pushed its summary and Done button out of view: {sorted(by_label)!r}")
commit = by_label.get("Add task")
if commit is None:
    raise AssertionError(f"Adjust panel hid the Add task button; visible: {sorted(by_label)!r}")
commit_height = bounds(commit)[3] - bounds(commit)[1]
controls = ["Impact Low, selected", "Impact Medium", "Impact High",
            "Effort Low, selected", "Effort Medium", "Effort High",
            "Quick win, on", "Urgent, off"]
for label in controls:
    node = by_label.get(label)
    if node is None:
        raise AssertionError(f"Adjust panel is missing {label!r}; visible: {sorted(by_label)!r}")
    x1, y1, x2, y2 = bounds(node)
    if y2 - y1 < commit_height * 0.9:
        raise AssertionError(f"{label!r} is {y2 - y1}px tall; expected about the {commit_height}px Add task button")
    if (y1 + y2) // 2 < screen_height // 2:
        raise AssertionError(f"{label!r} sits at y={(y1 + y2) // 2}, above the middle of a {screen_height}px screen")
PY
tap_ui_label /sdcard/window-adjust-pick.xml "$SCREENSHOT_DIR/window-adjust-pick.xml" "Impact High"
sleep 1
assert_ui_labels window-adjust-picked "Impact High, selected" "Impact Low"

assert_adjust_panel_closed() {
  snapshot_ui "$1"
  python3 - "$SCREENSHOT_DIR/$1.xml" "$2" <<'PY'
import sys
import xml.etree.ElementTree as ET

path, why = sys.argv[1:]
labels = {value for node in ET.parse(path).getroot().iter("node")
          for value in (node.attrib.get("text", ""), node.attrib.get("content-desc", "")) if value}
if any(label.startswith(("Impact ", "Effort ")) for label in labels):
    raise AssertionError(f"{why}: Adjust panel still open: {sorted(labels)!r}")
# The "New task" heading scrolls away on this short screen; the sheet's own buttons do not.
if "Add task" not in labels or "Cancel" not in labels:
    raise AssertionError(f"{why}: the sheet and its draft are gone: {sorted(labels)!r}")
PY
}

# Back peels the panel, as it would the keyboard; the sheet and its draft stay.
adb shell input keyevent KEYCODE_BACK
sleep 1
assert_adjust_panel_closed window-adjust-back "Back with the panel open"

# Reopen from the summary row, then tap the title: the keyboard returns and the panel yields.
tap_ui_label /sdcard/window-adjust-reopen.xml "$SCREENSHOT_DIR/window-adjust-reopen.xml" "Assumed:" prefix
sleep 1
assert_ui_labels window-adjust-reopened "Impact High, selected"
tap_ui_label /sdcard/window-adjust-title.xml "$SCREENSHOT_DIR/window-adjust-title.xml" "What needs doing?"
sleep 2
if ! adb shell dumpsys input_method | grep -q 'mInputShown=true'; then
  echo "Adjust panel regression requires the soft keyboard to reopen from the title field" >&2
  exit 1
fi
assert_adjust_panel_closed window-adjust-yielded "Keyboard reopened from the title"

# From the keyboard, Adjust swaps the keyboard for the panel. On this short
# screen the Adjust row sits below the fold while typing, so scroll to it first.
python3 - <<'PY'
import re
import xml.etree.ElementTree as ET

root = ET.parse("app/build/verification-screenshots/window-adjust-yielded.xml").getroot()
anchor = next(node for node in root.iter("node") if node.attrib.get("text") == "Add details")
x1, y1, x2, y2 = map(int, re.findall(r"\d+", anchor.attrib["bounds"]))
with open("app/build/verification-screenshots/adjust-scroll-swipe.txt", "w", encoding="utf-8") as out:
    out.write(f"{(x1 + x2) // 2} {(y1 + y2) // 2} {max(0, (y1 + y2) // 2 - 320)}\n")
PY
read adjust_swipe_x adjust_swipe_from adjust_swipe_to < "$SCREENSHOT_DIR/adjust-scroll-swipe.txt"
adb shell input swipe "$adjust_swipe_x" "$adjust_swipe_from" "$adjust_swipe_x" "$adjust_swipe_to" 400
sleep 1
tap_ui_label /sdcard/window-adjust-from-keyboard.xml "$SCREENSHOT_DIR/window-adjust-from-keyboard.xml" "Assumed:" prefix
sleep 2
if adb shell dumpsys input_method | grep -q 'mInputShown=true'; then
  echo "Adjust must dismiss the soft keyboard before showing its panel" >&2
  exit 1
fi
adb exec-out screencap -p > "$SCREENSHOT_DIR/02a2-adjust-panel-from-keyboard.png"
assert_ui_labels window-adjust-swapped "Impact High, selected" "Effort Low, selected" "Add task" "Done"
tap_ui_label /sdcard/window-adjust-restore.xml "$SCREENSHOT_DIR/window-adjust-restore.xml" "Impact Low"
sleep 1
assert_ui_labels window-adjust-restored "Impact Low, selected"

# Done hands the space back: the panel opened from the keyboard, so the keyboard returns.
tap_ui_label /sdcard/window-adjust-done.xml "$SCREENSHOT_DIR/window-adjust-done.xml" "Assumed:" prefix
sleep 2
assert_adjust_panel_closed window-adjust-done-closed "Done from the panel"
if ! adb shell dumpsys input_method | grep -q 'mInputShown=true'; then
  echo "Done must bring the soft keyboard back when the panel was opened from it" >&2
  exit 1
fi
adb shell input keyevent KEYCODE_BACK
sleep 1

# Reminder controls are progressive: open settings, choose a schedule, then edit recurrence.
tap_ui_label /sdcard/window-reminder-closed.xml "$SCREENSHOT_DIR/window-reminder-closed.xml" "Set reminder"
sleep 1
tap_ui_label /sdcard/window-reminder-options.xml "$SCREENSHOT_DIR/window-reminder-options.xml" "Tomorrow"
sleep 1
adb exec-out screencap -p > "$SCREENSHOT_DIR/02d-reminder-settings.png"
adb shell uiautomator dump /sdcard/window-reminder-active.xml >/dev/null
adb pull /sdcard/window-reminder-active.xml "$SCREENSHOT_DIR/window-reminder-active.xml" >/dev/null
python3 - <<'PY'
import re
import xml.etree.ElementTree as ET

root = ET.parse("app/build/verification-screenshots/window-reminder-active.xml").getroot()
for label in ("Repeats every", "Repeat interval:", "Repeat unit:", "Clear reminder", "Close reminder settings"):
    node = next((n for n in root.iter("node")
                 if n.attrib.get("content-desc", "").startswith(label)), None)
    if node is None:
        raise AssertionError(f"Active reminder settings missing {label!r}")
    bounds = list(map(int, re.findall(r"\d+", node.attrib["bounds"])))
    if bounds[0] < 0 or bounds[2] > 720 or bounds[2] <= bounds[0] or bounds[3] <= bounds[1]:
        raise AssertionError(f"Reminder control {label!r} is outside the viewport: {bounds!r}")
PY

# Custom scheduling supports date and time confirmation in the day theme.
tap_ui_label /sdcard/window-day-custom-anchor.xml "$SCREENSHOT_DIR/window-day-custom-anchor.xml" "Custom date & time"
sleep 1
adb exec-out screencap -p > "$SCREENSHOT_DIR/02e-day-date-picker.png"
assert_ui_labels window-day-date-picker "OK" "CANCEL"
tap_ui_label /sdcard/window-day-date-confirm.xml "$SCREENSHOT_DIR/window-day-date-confirm.xml" "OK"
sleep 1
adb exec-out screencap -p > "$SCREENSHOT_DIR/02f-day-time-picker.png"
assert_ui_labels window-day-time-picker "OK" "CANCEL"
tap_ui_label /sdcard/window-day-time-confirm.xml "$SCREENSHOT_DIR/window-day-time-confirm.xml" "OK"
sleep 1

tap_ui_label /sdcard/window-repeat-menu-anchor.xml "$SCREENSHOT_DIR/window-repeat-menu-anchor.xml" "Repeat unit:" prefix
sleep 1
tap_ui_label /sdcard/window-repeat-menu.xml "$SCREENSHOT_DIR/window-repeat-menu.xml" "Days"
sleep 1
adb shell uiautomator dump /sdcard/window-repeat-days.xml >/dev/null
adb pull /sdcard/window-repeat-days.xml "$SCREENSHOT_DIR/window-repeat-days.xml" >/dev/null
python3 - <<'PY'
import xml.etree.ElementTree as ET

root = ET.parse("app/build/verification-screenshots/window-repeat-days.xml").getroot()
interval = next((n for n in root.iter("node")
                 if n.attrib.get("content-desc", "").startswith("Repeat interval:")), None)
if interval is None or interval.attrib.get("class") != "android.widget.EditText" or interval.attrib.get("enabled") == "false":
    raise AssertionError("Selecting Days must expose an editable repeat interval")
if not any(n.attrib.get("content-desc", "").startswith("Repeat unit: Days") for n in root.iter("node")):
    raise AssertionError("Repeat-unit selection was not retained")
PY

# With a nonempty title, only invalid recurrence should disable saving.
tap_ui_label /sdcard/window-repeat-title-anchor.xml "$SCREENSHOT_DIR/window-repeat-title-anchor.xml" "What needs doing?"
adb shell input text Tdd
adb shell input keyevent KEYCODE_BACK
sleep 1
tap_ui_label /sdcard/window-repeat-interval-anchor.xml "$SCREENSHOT_DIR/window-repeat-interval-anchor.xml" "Repeat interval:" prefix
sleep 1
# The numeric interval selects its current value on focus.
adb shell input text 0
sleep 1
adb shell dumpsys input_method > "$SCREENSHOT_DIR/repeat-keyboard-state.txt"
if ! grep -q 'mInputShown=true' "$SCREENSHOT_DIR/repeat-keyboard-state.txt"; then
  echo "Repeat interval regression requires the soft keyboard to be open" >&2
  exit 1
fi
snapshot_ui window-repeat-invalid-keyboard
adb exec-out screencap -p > "$SCREENSHOT_DIR/02g-repeat-invalid-keyboard.png"
python3 - <<'PY'
import xml.etree.ElementTree as ET
root = ET.parse("app/build/verification-screenshots/window-repeat-invalid-keyboard.xml").getroot()
interval = next((n for n in root.iter("node")
                 if n.attrib.get("content-desc", "").startswith("Repeat interval: invalid")), None)
assert interval is not None and interval.attrib.get("text") == "0", "Invalid interval must remain visibly invalid without coercion"
save = next(n for n in root.iter("node") if n.attrib.get("text") == "Add task")
assert save.attrib.get("enabled") == "false", "Invalid recurrence must disable Add task even with a nonempty title"
PY

adb shell input keyevent KEYCODE_DEL
adb shell input text 2
sleep 1
snapshot_ui window-repeat-valid-keyboard
adb exec-out screencap -p > "$SCREENSHOT_DIR/02h-repeat-valid-keyboard.png"
python3 - <<'PY'
import re
import xml.etree.ElementTree as ET
root = ET.parse("app/build/verification-screenshots/window-repeat-valid-keyboard.xml").getroot()
interval = next((n for n in root.iter("node")
                 if n.attrib.get("content-desc") == "Repeat interval: 2"), None)
assert interval is not None and interval.attrib.get("text") == "2", "Valid interval must retain the entered value"
assert interval.attrib.get("focused") == "true", "The deep repeat field must keep focus while typing"
save = next(n for n in root.iter("node") if n.attrib.get("text") == "Add task")
assert save.attrib.get("enabled") == "true", "Valid recurrence with a title must re-enable Add task"
bounds = lambda n: list(map(int, re.findall(r"\d+", n.attrib["bounds"])))
field, action = bounds(interval), bounds(save)
assert 0 <= field[1] < field[3] <= action[1], f"Focused repeat input must stay visible above the action strip: field={field}, action={action}"
assert field[3] - field[1] >= 80, f"Repeat field was clipped while the keyboard was open: {field}"
assert action[3] <= 900, f"Keyboard-open action strip is too low: {action}"
PY
adb shell input keyevent KEYCODE_BACK
sleep 1

tap_ui_label /sdcard/window-repeat-days-anchor.xml "$SCREENSHOT_DIR/window-repeat-days-anchor.xml" "Repeat unit:" prefix
sleep 1
tap_ui_label /sdcard/window-repeat-reset-menu.xml "$SCREENSHOT_DIR/window-repeat-reset-menu.xml" "No repeat"
sleep 1
tap_ui_label /sdcard/window-reminder-clear.xml "$SCREENSHOT_DIR/window-reminder-clear.xml" "Clear reminder"
sleep 1
# The settings card remains open after clearing so the user can choose another schedule.
tap_ui_label /sdcard/window-reminder-close.xml "$SCREENSHOT_DIR/window-reminder-close.xml" "Close reminder settings"
sleep 1
adb shell uiautomator dump /sdcard/window-reminder-reset.xml >/dev/null
adb pull /sdcard/window-reminder-reset.xml "$SCREENSHOT_DIR/window-reminder-reset.xml" >/dev/null
python3 - <<'PY'
import xml.etree.ElementTree as ET

root = ET.parse("app/build/verification-screenshots/window-reminder-reset.xml").getroot()
if not any(n.attrib.get("content-desc") == "Set reminder" for n in root.iter("node")):
    raise AssertionError("Clearing the reminder did not restore the unset clock")
if any(n.attrib.get("content-desc") == "Repeats every" for n in root.iter("node")):
    raise AssertionError("Closed reminder settings left recurrence controls in the capture sheet")
PY

# Remove the temporary validation title before the existing task-entry flow.
tap_ui_label /sdcard/window-repeat-title-reset.xml "$SCREENSHOT_DIR/window-repeat-title-reset.xml" "Tdd"
adb shell input keyevent KEYCODE_MOVE_END
adb shell input keyevent KEYCODE_DEL KEYCODE_DEL KEYCODE_DEL
adb shell input keyevent KEYCODE_BACK
sleep 1

read initial_list_x initial_list_y < "$SCREENSHOT_DIR/initial-list-pill-center.txt"
adb shell input tap "$initial_list_x" "$initial_list_y"
sleep 1
adb shell uiautomator dump /sdcard/window-initial-list-picker.xml
adb pull /sdcard/window-initial-list-picker.xml "$SCREENSHOT_DIR/window-initial-list-picker.xml"

python3 - <<'PY'
import re
import xml.etree.ElementTree as ET

SCREENSHOT_DIR = "app/build/verification-screenshots"

def center(bounds):
    x1, y1, x2, y2 = map(int, re.findall(r"\d+", bounds))
    return (x1 + x2) // 2, (y1 + y2) // 2

root = ET.parse(f"{SCREENSHOT_DIR}/window-initial-list-picker.xml").getroot()
new_list = next(node for node in root.iter("node") if node.attrib.get("text") == "New list")
x, y = center(new_list.attrib["bounds"])
with open(f"{SCREENSHOT_DIR}/new-list-choice-center.txt", "w") as f:
    f.write(f"{x} {y}\n")
PY

read new_list_x new_list_y < "$SCREENSHOT_DIR/new-list-choice-center.txt"
adb shell input tap "$new_list_x" "$new_list_y"
sleep 1
adb shell uiautomator dump /sdcard/window-create-list.xml
adb pull /sdcard/window-create-list.xml "$SCREENSHOT_DIR/window-create-list.xml"

python3 - <<'PY'
import re
import xml.etree.ElementTree as ET

SCREENSHOT_DIR = "app/build/verification-screenshots"

def center(bounds):
    x1, y1, x2, y2 = map(int, re.findall(r"\d+", bounds))
    return (x1 + x2) // 2, (y1 + y2) // 2

root = ET.parse(f"{SCREENSHOT_DIR}/window-create-list.xml").getroot()
edit = next(node for node in root.iter("node")
            if node.attrib.get("class") == "android.widget.EditText")
x, y = center(edit.attrib["bounds"])
with open(f"{SCREENSHOT_DIR}/new-list-name-center.txt", "w") as f:
    f.write(f"{x} {y}\n")
PY

read new_list_name_x new_list_name_y < "$SCREENSHOT_DIR/new-list-name-center.txt"
adb shell input tap "$new_list_name_x" "$new_list_name_y"
adb shell input text Work
adb shell input keyevent KEYCODE_BACK || true
sleep 1
adb shell uiautomator dump /sdcard/window-create-list-filled.xml
adb pull /sdcard/window-create-list-filled.xml "$SCREENSHOT_DIR/window-create-list-filled.xml"

python3 - <<'PY'
import re
import xml.etree.ElementTree as ET

SCREENSHOT_DIR = "app/build/verification-screenshots"

def center(bounds):
    x1, y1, x2, y2 = map(int, re.findall(r"\d+", bounds))
    return (x1 + x2) // 2, (y1 + y2) // 2

root = ET.parse(f"{SCREENSHOT_DIR}/window-create-list-filled.xml").getroot()
create = next(node for node in root.iter("node") if node.attrib.get("text") == "CREATE")
x, y = center(create.attrib["bounds"])
with open(f"{SCREENSHOT_DIR}/create-list-button-center.txt", "w") as f:
    f.write(f"{x} {y}\n")
PY

read create_list_x create_list_y < "$SCREENSHOT_DIR/create-list-button-center.txt"
adb shell input tap "$create_list_x" "$create_list_y"
sleep 2
if adb shell dumpsys input_method | grep -q 'mInputShown=true'; then
  adb shell input keyevent KEYCODE_BACK || true
  sleep 1
fi
adb shell uiautomator dump /sdcard/window-after-list-create.xml
adb pull /sdcard/window-after-list-create.xml "$SCREENSHOT_DIR/window-after-list-create.xml"

python3 - <<'PY'
import re
import xml.etree.ElementTree as ET

SCREENSHOT_DIR = "app/build/verification-screenshots"

def center(bounds):
    x1, y1, x2, y2 = map(int, re.findall(r"\d+", bounds))
    return (x1 + x2) // 2, (y1 + y2) // 2

root = ET.parse(f"{SCREENSHOT_DIR}/window-after-list-create.xml").getroot()
if not any(node.attrib.get("content-desc", "").startswith("List: Work")
           for node in root.iter("node")):
    raise AssertionError("New list was not assigned through the sheet picker")
edit = next(node for node in root.iter("node")
            if node.attrib.get("class") == "android.widget.EditText")
x, y = center(edit.attrib["bounds"])
with open(f"{SCREENSHOT_DIR}/title-input-center.txt", "w") as f:
    f.write(f"{x} {y}\n")
PY

read title_x title_y < "$SCREENSHOT_DIR/title-input-center.txt"
adb shell input tap "$title_x" "$title_y"
sleep 1
adb shell input text CI_task_with_a_long_title_that_should_wrap_fully
sleep 1
adb exec-out screencap -p > "$SCREENSHOT_DIR/02b-keyboard-open.png"
adb shell uiautomator dump /sdcard/window-keyboard-open.xml
adb pull /sdcard/window-keyboard-open.xml "$SCREENSHOT_DIR/window-keyboard-open.xml"

python3 - <<'PY'
import re
import xml.etree.ElementTree as ET

SCREENSHOT_DIR = "app/build/verification-screenshots"

def bounds(node):
    return list(map(int, re.findall(r"\d+", node.attrib["bounds"])))

root = ET.parse(f"{SCREENSHOT_DIR}/window-keyboard-open.xml").getroot()
save = next(node for node in root.iter("node") if node.attrib.get("text") in {"Add task", "Save"})
edits = [node for node in root.iter("node")
         if node.attrib.get("class") == "android.widget.EditText"]
if len(edits) != 1:
    raise AssertionError(f"Collapsed add panel should expose one text field, found {len(edits)}")
edit = edits[0]
add_details = next(node for node in root.iter("node")
                   if node.attrib.get("content-desc") == "Add task details")
if add_details.attrib.get("visible-to-user") == "false":
    raise AssertionError("Add details action is not visible while the keyboard is open")
save_bounds = bounds(save)
edit_bounds = bounds(edit)

if save.attrib.get("visible-to-user") == "false":
    raise AssertionError("Add task action is not visible while the keyboard is open")
if save_bounds[3] > 900:
    raise AssertionError(f"Add task action is too low with keyboard open: {save_bounds}")
if edit_bounds[3] > save_bounds[1]:
    raise AssertionError(f"Task input overlaps action row: input={edit_bounds}, action={save_bounds}")

details_bounds = bounds(add_details)
with open(f"{SCREENSHOT_DIR}/add-details-center.txt", "w") as f:
    f.write(f"{(details_bounds[0] + details_bounds[2]) // 2} "
            f"{(details_bounds[1] + details_bounds[3]) // 2}\n")
PY

read details_x details_y < "$SCREENSHOT_DIR/add-details-center.txt"
adb shell input tap "$details_x" "$details_y"
sleep 1
adb shell uiautomator dump /sdcard/window-details-open.xml
adb pull /sdcard/window-details-open.xml "$SCREENSHOT_DIR/window-details-open.xml"

python3 - <<'PY'
import re
import xml.etree.ElementTree as ET

SCREENSHOT_DIR = "app/build/verification-screenshots"

def center(bounds):
    x1, y1, x2, y2 = map(int, re.findall(r"\d+", bounds))
    return (x1 + x2) // 2, (y1 + y2) // 2

root = ET.parse(f"{SCREENSHOT_DIR}/window-details-open.xml").getroot()
edits = [node for node in root.iter("node")
         if node.attrib.get("class") == "android.widget.EditText"]
if len(edits) != 2:
    raise AssertionError(f"Expanded details panel should expose two text fields, found {len(edits)}")
notes = edits[1]
x, y = center(notes.attrib["bounds"])
with open(f"{SCREENSHOT_DIR}/notes-input-center.txt", "w") as f:
    f.write(f"{x} {y}\n")
PY

read notes_x notes_y < "$SCREENSHOT_DIR/notes-input-center.txt"
adb shell input tap "$notes_x" "$notes_y"
adb shell input text Reference_line_one
adb shell input keyevent KEYCODE_ENTER
adb shell input text Reference_line_two
sleep 1
adb exec-out screencap -p > "$SCREENSHOT_DIR/02c-details-keyboard-open.png"

adb shell input keyevent KEYCODE_BACK || true
sleep 1
adb shell uiautomator dump /sdcard/window-before-save.xml
adb pull /sdcard/window-before-save.xml "$SCREENSHOT_DIR/window-before-save.xml"

python3 - <<'PY'
import re
import xml.etree.ElementTree as ET

SCREENSHOT_DIR = "app/build/verification-screenshots"

def center(bounds):
    x1, y1, x2, y2 = map(int, re.findall(r"\d+", bounds))
    return (x1 + x2) // 2, (y1 + y2) // 2

root = ET.parse(f"{SCREENSHOT_DIR}/window-before-save.xml").getroot()
save = next(node for node in root.iter("node") if node.attrib.get("text") in {"Add task", "Update task"})
x, y = center(save.attrib["bounds"])
with open(f"{SCREENSHOT_DIR}/save-button-center.txt", "w") as f:
    f.write(f"{x} {y}\n")
PY

read save_x save_y < "$SCREENSHOT_DIR/save-button-center.txt"
adb shell input tap "$save_x" "$save_y"
sleep 2
adb exec-out screencap -p > "$SCREENSHOT_DIR/03-after-add.png"
adb shell uiautomator dump /sdcard/window-after-add.xml
adb pull /sdcard/window-after-add.xml "$SCREENSHOT_DIR/window-after-add.xml"

wait_for_server_task "CI_task_with_a_long_title_that_should_wrap_fully" \
  "$SCREENSHOT_DIR/server-state-after-android-add.json"

python3 - <<'PY'
import json

with open("app/build/verification-screenshots/server-state-after-android-add.json", encoding="utf-8") as source:
    state = json.load(source)
matches = [task for task in state["tasks"]
           if task.get("title") == "CI_task_with_a_long_title_that_should_wrap_fully"]
if len(matches) != 1:
    raise AssertionError(f"Expected one exact Android-created task, found {len(matches)}")
task = matches[0]
if task.get("notes") != "Reference_line_one\nReference_line_two" or task.get("category") != "Work":
    raise AssertionError(f"Android-created task reached /api/state with unexpected data: {task!r}")
PY

python3 - <<'PY'
import re
import xml.etree.ElementTree as ET

SCREENSHOT_DIR = "app/build/verification-screenshots"

def center(bounds):
    x1, y1, x2, y2 = map(int, re.findall(r"\d+", bounds))
    return (x1 + x2) // 2, (y1 + y2) // 2

root = ET.parse(f"{SCREENSHOT_DIR}/window-after-add.xml").getroot()
tasks = [node for node in root.iter("node")
         if node.attrib.get("text", "").startswith("CI_task")]
task = max(tasks, key=lambda node: center(node.attrib["bounds"])[1])
x, y = center(task.attrib["bounds"])
with open(f"{SCREENSHOT_DIR}/task-row-center.txt", "w") as f:
    f.write(f"{x} {y}\n")
with open(f"{SCREENSHOT_DIR}/task-row-collapsed-height.txt", "w") as f:
    _, y1, _, y2 = map(int, re.findall(r"\d+", task.attrib["bounds"]))
    f.write(f"{y2 - y1}\n")
PY

read task_x task_y < "$SCREENSHOT_DIR/task-row-center.txt"
adb shell input tap "$task_x" "$task_y"
sleep 1
adb exec-out screencap -p > "$SCREENSHOT_DIR/03b-after-task-tap.png"
adb shell uiautomator dump /sdcard/window-after-task-tap.xml
adb pull /sdcard/window-after-task-tap.xml "$SCREENSHOT_DIR/window-after-task-tap.xml"

python3 - <<'PY'
import re
import xml.etree.ElementTree as ET

SCREENSHOT_DIR = "app/build/verification-screenshots"

def center(bounds):
    x1, y1, x2, y2 = map(int, re.findall(r"\d+", bounds))
    return (x1 + x2) // 2, (y1 + y2) // 2

root = ET.parse(f"{SCREENSHOT_DIR}/window-after-task-tap.xml").getroot()
expanded = next((node for node in root.iter("node")
                 if node.attrib.get("content-desc", "").startswith(
                         "Expanded content for CI_task")), None)
if expanded is None:
    raise AssertionError("Tapping a task did not reveal its full content")
with open(f"{SCREENSHOT_DIR}/task-row-collapsed-height.txt") as f:
    collapsed_height = int(f.read().strip())
expanded_bounds = list(map(int, re.findall(r"\d+", expanded.attrib["bounds"])))
if expanded_bounds[3] - expanded_bounds[1] <= collapsed_height:
    raise AssertionError("Expanded task content did not wrap beyond one line")
texts = {node.attrib.get("text", "") for node in root.iter("node")}
if "Save" in texts:
    raise AssertionError("Tapping a task opened the edit sheet instead of its content")
if any(text.startswith("Impact:") or text in {"Quick win", "Long-press to edit"}
       for text in texts):
    raise AssertionError("Task expansion exposed priority metadata instead of task content")
if not any("Reference_line_one" in text and "Reference_line_two" in text for text in texts):
    raise AssertionError("Expanded task content did not show saved details")
PY

adb shell input swipe "$task_x" "$task_y" "$task_x" "$task_y" 700
sleep 1
adb exec-out screencap -p > "$SCREENSHOT_DIR/03c-after-task-long-press.png"
adb shell uiautomator dump /sdcard/window-after-task-long-press.xml
adb pull /sdcard/window-after-task-long-press.xml "$SCREENSHOT_DIR/window-after-task-long-press.xml"

python3 - <<'PY'
import re
import xml.etree.ElementTree as ET

SCREENSHOT_DIR = "app/build/verification-screenshots"

def center(bounds):
    x1, y1, x2, y2 = map(int, re.findall(r"\d+", bounds))
    return (x1 + x2) // 2, (y1 + y2) // 2

root = ET.parse(f"{SCREENSHOT_DIR}/window-after-task-long-press.xml").getroot()
texts = {node.attrib.get("text", "") for node in root.iter("node")}
if "Save" not in texts:
    raise AssertionError("Long-pressing a task did not open its edit sheet")
edits = [node for node in root.iter("node")
         if node.attrib.get("class") == "android.widget.EditText"]
notes = edits[1] if len(edits) > 1 else None
if notes is None or "Reference_line_one" not in notes.attrib.get("text", ""):
    raise AssertionError("Editing task did not restore saved details")
list_pill = next((node for node in root.iter("node")
                  if node.attrib.get("content-desc", "").startswith("List: Work")), None)
if list_pill is None:
    raise AssertionError("Edit sheet did not expose current list picker")
x, y = center(list_pill.attrib["bounds"])
with open(f"{SCREENSHOT_DIR}/list-pill-center.txt", "w") as f:
    f.write(f"{x} {y}\n")
PY

read list_pill_x list_pill_y < "$SCREENSHOT_DIR/list-pill-center.txt"
adb shell input tap "$list_pill_x" "$list_pill_y"
sleep 1
adb shell uiautomator dump /sdcard/window-list-picker.xml
adb pull /sdcard/window-list-picker.xml "$SCREENSHOT_DIR/window-list-picker.xml"

python3 - <<'PY'
import re
import xml.etree.ElementTree as ET

SCREENSHOT_DIR = "app/build/verification-screenshots"

def center(bounds):
    x1, y1, x2, y2 = map(int, re.findall(r"\d+", bounds))
    return (x1 + x2) // 2, (y1 + y2) // 2

root = ET.parse(f"{SCREENSHOT_DIR}/window-list-picker.xml").getroot()
no_list = next(node for node in root.iter("node") if node.attrib.get("text") == "No list")
x, y = center(no_list.attrib["bounds"])
with open(f"{SCREENSHOT_DIR}/no-list-choice-center.txt", "w") as f:
    f.write(f"{x} {y}\n")
PY

read no_list_x no_list_y < "$SCREENSHOT_DIR/no-list-choice-center.txt"
adb shell input tap "$no_list_x" "$no_list_y"
sleep 1
adb shell uiautomator dump /sdcard/window-after-list-choice.xml
adb pull /sdcard/window-after-list-choice.xml "$SCREENSHOT_DIR/window-after-list-choice.xml"

python3 - <<'PY'
import re
import xml.etree.ElementTree as ET

SCREENSHOT_DIR = "app/build/verification-screenshots"

def center(bounds):
    x1, y1, x2, y2 = map(int, re.findall(r"\d+", bounds))
    return (x1 + x2) // 2, (y1 + y2) // 2

root = ET.parse(f"{SCREENSHOT_DIR}/window-after-list-choice.xml").getroot()
if not any(node.attrib.get("content-desc", "").startswith("List: No list")
           for node in root.iter("node")):
    raise AssertionError("List picker did not update task destination")
save = next(node for node in root.iter("node") if node.attrib.get("text") == "Save")
x, y = center(save.attrib["bounds"])
with open(f"{SCREENSHOT_DIR}/edit-save-center.txt", "w") as f:
    f.write(f"{x} {y}\n")
PY

read edit_save_x edit_save_y < "$SCREENSHOT_DIR/edit-save-center.txt"
adb shell input tap "$edit_save_x" "$edit_save_y"
sleep 2
adb shell uiautomator dump /sdcard/window-after-task-move.xml
adb pull /sdcard/window-after-task-move.xml "$SCREENSHOT_DIR/window-after-task-move.xml"

python3 - <<'PY'
import re
import xml.etree.ElementTree as ET

SCREENSHOT_DIR = "app/build/verification-screenshots"

def center(bounds):
    x1, y1, x2, y2 = map(int, re.findall(r"\d+", bounds))
    return (x1 + x2) // 2, (y1 + y2) // 2

root = ET.parse(f"{SCREENSHOT_DIR}/window-after-task-move.xml").getroot()
tasks = [node for node in root.iter("node")
         if node.attrib.get("text", "").startswith("CI_task")]
# The expanded row can sit behind the floating dock on a large-font screen.
# Reopen the unobscured hero rather than sending a long press into the dock.
task = min(tasks, key=lambda node: center(node.attrib["bounds"])[1])
x, y = center(task.attrib["bounds"])
with open(f"{SCREENSHOT_DIR}/moved-task-center.txt", "w") as f:
    f.write(f"{x} {y}\n")
PY

read moved_task_x moved_task_y < "$SCREENSHOT_DIR/moved-task-center.txt"
adb shell input swipe "$moved_task_x" "$moved_task_y" "$moved_task_x" "$moved_task_y" 700
sleep 1
adb shell uiautomator dump /sdcard/window-after-move-reopen.xml
adb pull /sdcard/window-after-move-reopen.xml "$SCREENSHOT_DIR/window-after-move-reopen.xml"

python3 - <<'PY'
import re
import xml.etree.ElementTree as ET

SCREENSHOT_DIR = "app/build/verification-screenshots"

def center(bounds):
    x1, y1, x2, y2 = map(int, re.findall(r"\d+", bounds))
    return (x1 + x2) // 2, (y1 + y2) // 2

root = ET.parse(f"{SCREENSHOT_DIR}/window-after-move-reopen.xml").getroot()
if not any(node.attrib.get("content-desc", "").startswith("List: No list")
           for node in root.iter("node")):
    raise AssertionError("Moved task did not persist its No list destination")
cancel = next(node for node in root.iter("node") if node.attrib.get("text") == "Cancel")
x, y = center(cancel.attrib["bounds"])
with open(f"{SCREENSHOT_DIR}/move-verify-cancel-center.txt", "w") as f:
    f.write(f"{x} {y}\n")
PY

read move_cancel_x move_cancel_y < "$SCREENSHOT_DIR/move-verify-cancel-center.txt"
adb shell input tap "$move_cancel_x" "$move_cancel_y"
sleep 1
# Find a row that is fully above the floating dock before testing its touch
# target. Scroll the task body in bounded steps if large-font content is lower.
completion_target_ready=0
for attempt in 1 2 3 4; do
  adb shell uiautomator dump /sdcard/window-after-edit-close.xml >/dev/null
  adb pull /sdcard/window-after-edit-close.xml "$SCREENSHOT_DIR/window-after-edit-close.xml" >/dev/null
  if python3 - <<'PY'
import re
import xml.etree.ElementTree as ET

SCREENSHOT_DIR = "app/build/verification-screenshots"

def center(bounds):
    x1, y1, x2, y2 = map(int, re.findall(r"\d+", bounds))
    return (x1 + x2) // 2, (y1 + y2) // 2

root = ET.parse(f"{SCREENSHOT_DIR}/window-after-edit-close.xml").getroot()
parents = {child: parent for parent in root.iter() for child in parent}
title = "CI_task_with_a_long_title_that_should_wrap_fully"
candidates = []
for checkbox in root.iter("node"):
    if checkbox.attrib.get("class") != "android.widget.CheckBox":
        continue
    parent = parents.get(checkbox)
    while parent is not None:
        if any(node.attrib.get("text") == title for node in parent.iter("node")):
            x1, y1, x2, y2 = map(int, re.findall(r"\d+", parent.attrib["bounds"]))
            candidates.append(((x2 - x1) * (y2 - y1), checkbox))
            break
        parent = parents.get(parent)
if not candidates:
    raise AssertionError("Could not find the completion circle for the Android-created task")
_, checkbox = min(candidates, key=lambda candidate: candidate[0])
x, y = center(checkbox.attrib["bounds"])
overlays = [n for n in root.iter("node") if n.attrib.get("content-desc") in
            {"Previous list", "Next list", "Add task"}]
overlay_top = min(int(re.findall(r"\d+", n.attrib["bounds"])[1]) for n in overlays)
appbar = [n for n in root.iter("node") if n.attrib.get("text", "").endswith("All Tasks")
          or n.attrib.get("content-desc") == "Search tasks"]
appbar_bottom = max(int(re.findall(r"\d+", n.attrib["bounds"])[3]) for n in appbar)
if not (appbar_bottom + 24 < y < overlay_top - 24):
    print(f"Completion row is outside unobscured body: center={y}, appbar={appbar_bottom}, overlay={overlay_top}", file=__import__("sys").stderr)
    raise SystemExit(2)
x1, _, x2, _ = map(int, re.findall(r"\d+", checkbox.attrib["bounds"]))
# The emulator density is 320dpi (2 physical px per dp). This lands 12dp
# from the center: outside the 9dp visual ring, inside its 24dp touch radius.
off_ring_x = x + 24
assert off_ring_x > x2, f"Regression tap must be outside the visual circle: {checkbox.attrib['bounds']}"
with open(f"{SCREENSHOT_DIR}/checkbox-center.txt", "w") as f:
    f.write(f"{off_ring_x} {y}\n")
PY
  then
    completion_target_ready=1
    break
  fi
  adb shell input swipe 640 820 640 420 300
  sleep 1
 done
if [ "$completion_target_ready" != 1 ]; then
  echo "The intended task completion target never became unobscured after bounded scrolling" >&2
  exit 1
fi
adb exec-out screencap -p > "$SCREENSHOT_DIR/03d-before-off-ring-complete.png"

curl -fsS http://127.0.0.1:8787/api/state > "$SCREENSHOT_DIR/server-state-before-off-ring-complete.json"
python3 - <<'PY'
import json
with open("app/build/verification-screenshots/server-state-before-off-ring-complete.json") as source:
    state = json.load(source)
task = next(t for t in state["tasks"] if t["title"] == "CI_task_with_a_long_title_that_should_wrap_fully")
assert not task["completed"], "The off-ring regression test must start with an incomplete task"
PY

read check_x check_y < "$SCREENSHOT_DIR/checkbox-center.txt"
adb shell input tap "$check_x" "$check_y"
sleep 1
adb exec-out screencap -p > "$SCREENSHOT_DIR/04-after-checkbox-complete.png"
adb shell uiautomator dump /sdcard/window-after-checkbox-complete.xml
adb pull /sdcard/window-after-checkbox-complete.xml "$SCREENSHOT_DIR/window-after-checkbox-complete.xml"

# A screenshot alone cannot prove that the expanded touch target completed
# the intended task. Verify the same stable ID and completion delta via sync.
python3 - <<'PY'
import json
import time
import urllib.error
import urllib.request

folder = "app/build/verification-screenshots"
with open(f"{folder}/server-state-before-off-ring-complete.json") as source:
    before = json.load(source)
title = "CI_task_with_a_long_title_that_should_wrap_fully"
expected = next(task for task in before["tasks"] if task["title"] == title)
before_completed = {task["id"] for task in before["tasks"] if task["completed"]}
last_error = "completion was absent"
for _ in range(30):
    try:
        with urllib.request.urlopen("http://127.0.0.1:8787/api/state", timeout=2) as response:
            after = json.load(response)
        actual = next((task for task in after["tasks"] if task["id"] == expected["id"]), None)
        if actual is not None and actual["completed"]:
            after_completed = {task["id"] for task in after["tasks"] if task["completed"]}
            assert after_completed == before_completed | {expected["id"]}, "Off-ring tap completed the wrong task or more than one task"
            assert actual["title"] == title, "Completion changed task identity"
            assert actual["updatedAt"] > expected["updatedAt"], "Completion did not advance the mutation timestamp"
            with open(f"{folder}/server-state-after-off-ring-complete.json", "w") as destination:
                json.dump(after, destination, indent=2)
                destination.write("\n")
            print(f"Off-ring completion synced: {expected['id']}; completed count {len(before_completed)} -> {len(after_completed)}")
            break
    except (OSError, ValueError, urllib.error.URLError) as error:
        last_error = str(error)
    time.sleep(1)
else:
    raise AssertionError(f"Off-ring tap did not complete the intended task within 30s: {last_error}")
PY

cat > "$SCREENSHOT_DIR/web-sync-request.json" <<'EOF'
{
  "tasks": [
    {
      "id": "ci-web-synced-task",
      "title": "Web_synced_task",
      "notes": "Created by the localhost smoke test",
      "impact": "H",
      "effort": "H",
      "dependency": "None",
      "category": null,
      "urgent": false,
      "quickTask": false,
      "snoozed": false,
      "recurringMit": false,
      "completed": false,
      "createdAt": 2000000000000,
      "updatedAt": 2000000000000,
      "reminderAt": 0,
      "reminderRepeatUnit": "none",
      "reminderRepeatEvery": 1
    }
  ],
  "taskTombstones": [],
  "categories": []
}
EOF
curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$SCREENSHOT_DIR/web-sync-request.json" \
  http://127.0.0.1:8787/api/sync > "$SCREENSHOT_DIR/server-state-after-web-post.json"

python3 - <<'PY'
import json

directory = "app/build/verification-screenshots"
with open(f"{directory}/web-sync-request.json", encoding="utf-8") as source:
    expected = json.load(source)["tasks"][0]
with open(f"{directory}/server-state-after-web-post.json", encoding="utf-8") as source:
    state = json.load(source)
actual = next((task for task in state["tasks"] if task.get("id") == expected["id"]), None)
if actual != expected:
    raise AssertionError(f"Server did not preserve the exact web task schema/timestamps: {actual!r}")
PY

# Return the scrollable body to its ambient controls after the row-target test.
# Vertical gestures stay inside the body and do not mutate any task.
more_options_ready=0
for attempt in 1 2 3 4; do
  snapshot_ui window-before-return-to-top
  if python3 - <<'PY'
import re
import xml.etree.ElementTree as ET
root = ET.parse("app/build/verification-screenshots/window-before-return-to-top.xml").getroot()
more = next((n for n in root.iter("node") if n.attrib.get("content-desc") == "More options"), None)
if more is None:
    raise SystemExit(2)
x1, y1, x2, y2 = map(int, re.findall(r"\d+", more.attrib["bounds"]))
appbar_bottom = max(int(re.findall(r"\d+", n.attrib["bounds"])[3]) for n in root.iter("node")
                    if n.attrib.get("text", "").endswith("All Tasks") or n.attrib.get("content-desc") == "Search tasks")
raise SystemExit(0 if x2 > x1 and y2 > y1 >= appbar_bottom else 2)
PY
  then
    more_options_ready=1
    break
  fi
  adb shell input swipe 640 420 640 820 300
  sleep 1
done
if [ "$more_options_ready" != 1 ]; then
  echo "Scrollable ambient controls did not return after bounded scrolling" >&2
  exit 1
fi

tap_ui_label /sdcard/window-before-manual-sync.xml \
  "$SCREENSHOT_DIR/window-before-manual-sync.xml" "More options"
sleep 1
tap_ui_label /sdcard/window-manual-sync-menu.xml \
  "$SCREENSHOT_DIR/window-manual-sync-menu.xml" "Sync now"

android_sync_visible=0
for attempt in $(seq 1 30); do
  sleep 1
  adb shell uiautomator dump /sdcard/window-after-web-sync.xml >/dev/null
  adb pull /sdcard/window-after-web-sync.xml "$SCREENSHOT_DIR/window-after-web-sync.xml" >/dev/null
  if python3 - <<'PY'
import xml.etree.ElementTree as ET

root = ET.parse("app/build/verification-screenshots/window-after-web-sync.xml").getroot()
labels = {value for node in root.iter("node")
          for value in (node.attrib.get("text", ""), node.attrib.get("content-desc", ""))
          if value}
raise SystemExit(0 if "Web_synced_task" in labels else 1)
PY
  then
    android_sync_visible=1
    break
  fi
done
if [ "$android_sync_visible" != 1 ]; then
  echo "Web_synced_task did not appear in Android after manual sync" >&2
  tail -n 100 "$SCREENSHOT_DIR/web-server.log" >&2 || true
  exit 1
fi
adb exec-out screencap -p > "$SCREENSHOT_DIR/05-after-web-sync.png"

# Search must filter locally and clearing it must restore the synchronized task.
tap_ui_label /sdcard/window-search-button.xml "$SCREENSHOT_DIR/window-search-button.xml" "Search tasks"
sleep 1
tap_ui_label /sdcard/window-search-query.xml "$SCREENSHOT_DIR/window-search-query.xml" "Search query"
adb shell input text ci_search_no_match_7281
adb shell input keyevent KEYCODE_BACK
sleep 1
tap_ui_label /sdcard/window-search-submit.xml "$SCREENSHOT_DIR/window-search-submit.xml" "Search"
sleep 1
adb shell uiautomator dump /sdcard/window-search-empty.xml >/dev/null
adb pull /sdcard/window-search-empty.xml "$SCREENSHOT_DIR/window-search-empty.xml" >/dev/null
python3 - <<'PY'
import xml.etree.ElementTree as ET

root = ET.parse("app/build/verification-screenshots/window-search-empty.xml").getroot()
if any(node.attrib.get("text") == "Web_synced_task" for node in root.iter("node")):
    raise AssertionError("A nonmatching task remained visible after search")
if not any(node.attrib.get("content-desc") == "Clear search" for node in root.iter("node")):
    raise AssertionError("Filtered task view must expose a reachable Clear search action")
PY
tap_ui_label /sdcard/window-search-clear.xml "$SCREENSHOT_DIR/window-search-clear.xml" "Clear search"
sleep 1
adb shell uiautomator dump /sdcard/window-search-restored.xml >/dev/null
adb pull /sdcard/window-search-restored.xml "$SCREENSHOT_DIR/window-search-restored.xml" >/dev/null
python3 - <<'PY'
import xml.etree.ElementTree as ET

root = ET.parse("app/build/verification-screenshots/window-search-restored.xml").getroot()
assert any(n.attrib.get("text") == "Web_synced_task" for n in root.iter("node")), "Clear search did not restore tasks"
PY

# Progress moved from a bottom tab into the overflow menu; the bottom tabs are gone.
tap_ui_label /sdcard/window-progress-more.xml "$SCREENSHOT_DIR/window-progress-more.xml" "More options"
sleep 1
tap_ui_label /sdcard/window-progress-menu.xml "$SCREENSHOT_DIR/window-progress-menu.xml" "Progress"
sleep 1
assert_ui_labels window-progress "Your progress" "Every task counts"
adb exec-out screencap -p > "$SCREENSHOT_DIR/05b-day-progress.png"
adb shell input keyevent KEYCODE_BACK
sleep 1
assert_ui_labels window-after-progress "Today" "PRIORITY INDEX" "Web_synced_task"
python3 - <<'PY'
import xml.etree.ElementTree as ET
root = ET.parse("app/build/verification-screenshots/window-after-progress.xml").getroot()
stale = [n.attrib.get("content-desc") for n in root.iter("node")
         if n.attrib.get("content-desc") in {"Focus", "Tasks", "Later", "Stats"}]
assert not stale, f"Removed bottom navigation is still present: {stale!r}"
PY

# Swiping a task away from the thumb parks it in the collapsible Later section,
# and Restore returns it to the active index.
snapshot_ui window-before-later-swipe
python3 - <<'PY'
import re
import xml.etree.ElementTree as ET
SCREENSHOT_DIR = "app/build/verification-screenshots"
root = ET.parse(f"{SCREENSHOT_DIR}/window-before-later-swipe.xml").getroot()
node = next(n for n in root.iter("node") if n.attrib.get("text") == "Legacy_low_priority_task")
_, y1, _, y2 = map(int, re.findall(r"\d+", node.attrib["bounds"]))
dock_top = min(int(re.findall(r"\d+", n.attrib["bounds"])[1]) for n in root.iter("node")
               if n.attrib.get("content-desc") in {"Previous list", "Next list", "Add task"})
y = (y1 + y2) // 2
assert y < dock_top - 24, f"Legacy row is hidden behind the dock: row={y}, dock={dock_top}"
with open(f"{SCREENSHOT_DIR}/later-swipe-y.txt", "w") as f:
    f.write(f"{y}\n")
PY
read later_y < "$SCREENSHOT_DIR/later-swipe-y.txt"
adb shell input swipe 620 "$later_y" 120 "$later_y" 250
sleep 2
adb exec-out screencap -p > "$SCREENSHOT_DIR/05c-day-later-collapsed.png"
assert_ui_labels window-later-collapsed "LATER" "Show 1 task in Later section"
python3 - <<'PY'
import xml.etree.ElementTree as ET
root = ET.parse("app/build/verification-screenshots/window-later-collapsed.xml").getroot()
assert not any(n.attrib.get("text") == "Legacy_low_priority_task" for n in root.iter("node")), (
    "A Later task must stay out of the active index while its section is collapsed")
PY
tap_ui_label /sdcard/window-later-open.xml "$SCREENSHOT_DIR/window-later-open.xml" "Show 1 task in Later section"
sleep 1
adb exec-out screencap -p > "$SCREENSHOT_DIR/05d-day-later-expanded.png"
assert_ui_labels window-later-expanded "Legacy_low_priority_task" "Restore task: Legacy_low_priority_task"
tap_ui_label /sdcard/window-later-restore.xml "$SCREENSHOT_DIR/window-later-restore.xml" "Restore task: Legacy_low_priority_task"
sleep 1
assert_ui_labels window-later-restored "Legacy_low_priority_task"
python3 - <<'PY'
import xml.etree.ElementTree as ET
root = ET.parse("app/build/verification-screenshots/window-later-restored.xml").getroot()
assert not any(n.attrib.get("text") == "LATER" for n in root.iter("node")), (
    "The Later section must disappear once it is empty")
PY

# Existing list selection and both dock arrows must apply real filters.
tap_ui_label /sdcard/window-list-select-anchor.xml "$SCREENSHOT_DIR/window-list-select-anchor.xml" "Choose list"
sleep 1
tap_ui_label /sdcard/window-list-select-legacy.xml "$SCREENSHOT_DIR/window-list-select-legacy.xml" "Legacy_list"
sleep 1
assert_ui_labels window-list-selected-legacy "Legacy_low_priority_task"
tap_ui_label /sdcard/window-list-return-anchor.xml "$SCREENSHOT_DIR/window-list-return-anchor.xml" "Choose list"
sleep 1
tap_ui_label /sdcard/window-list-return-all.xml "$SCREENSHOT_DIR/window-list-return-all.xml" "All"
sleep 1
assert_ui_labels window-list-all "Web_synced_task"
tap_ui_label /sdcard/window-list-next-anchor.xml "$SCREENSHOT_DIR/window-list-next-anchor.xml" "Next list"
sleep 1
assert_ui_labels window-list-next "Legacy_low_priority_task"
python3 - <<'PY'
import xml.etree.ElementTree as ET
root = ET.parse("app/build/verification-screenshots/window-list-next.xml").getroot()
selected = [n.attrib.get("content-desc") for n in root.iter("node")
            if n.attrib.get("content-desc", "").startswith("List: ") and n.attrib.get("selected") == "true"]
assert selected == ["List: Legacy_list"], f"Next list must move from All to the first user list: {selected!r}"
assert not any(n.attrib.get("content-desc") == "List: Recurring" for n in root.iter("node")), (
    "The built-in Recurring filter duplicated user lists and must stay removed")
PY
tap_ui_label /sdcard/window-list-previous-anchor.xml "$SCREENSHOT_DIR/window-list-previous-anchor.xml" "Previous list"
sleep 1
assert_ui_labels window-list-previous-all "Web_synced_task"
python3 - <<'PY'
import xml.etree.ElementTree as ET
root = ET.parse("app/build/verification-screenshots/window-list-previous-all.xml").getroot()
selected = [n.attrib.get("content-desc") for n in root.iter("node")
            if n.attrib.get("content-desc", "").startswith("List: ") and n.attrib.get("selected") == "true"]
assert selected == ["List: All"], f"Previous list must return to All: {selected!r}"
PY

# Verify every native surface in explicit night mode, including dialogs that
# otherwise inherit Android's light application theme.
tap_ui_label /sdcard/window-theme-day.xml "$SCREENSHOT_DIR/window-theme-day.xml" "Day theme"
sleep 1
capture_palette 06-night-home night
tap_ui_label /sdcard/window-night-progress-more.xml "$SCREENSHOT_DIR/window-night-progress-more.xml" "More options"
sleep 1
tap_ui_label /sdcard/window-night-progress-menu.xml "$SCREENSHOT_DIR/window-night-progress-menu.xml" "Progress"
sleep 1
capture_palette 06-night-progress night
adb shell input keyevent KEYCODE_BACK
sleep 1

tap_ui_label /sdcard/window-night-lists-anchor.xml "$SCREENSHOT_DIR/window-night-lists-anchor.xml" "Choose list"
sleep 1
capture_palette 07-night-list-picker night
adb shell input keyevent KEYCODE_BACK
sleep 1

tap_ui_label /sdcard/window-night-add-anchor.xml "$SCREENSHOT_DIR/window-night-add-anchor.xml" "Add task"
sleep 2
adb shell input keyevent KEYCODE_BACK
sleep 1
capture_palette 08-night-add night

tap_ui_label /sdcard/window-night-list-pill.xml "$SCREENSHOT_DIR/window-night-list-pill.xml" "List: No list" prefix
sleep 1
capture_palette 09-night-sheet-list-picker night
adb shell input keyevent KEYCODE_BACK
sleep 1

tap_ui_label /sdcard/window-night-reminder-anchor.xml "$SCREENSHOT_DIR/window-night-reminder-anchor.xml" "Set reminder"
sleep 1
tap_ui_label /sdcard/window-night-reminder-tomorrow.xml "$SCREENSHOT_DIR/window-night-reminder-tomorrow.xml" "Tomorrow"
sleep 1
capture_palette 10-night-reminder-settings night
snapshot_ui window-night-reminder-before-picker
# Cancelling either native picker must retain the exact reminder draft.
tap_ui_label /sdcard/window-night-custom-date-anchor.xml "$SCREENSHOT_DIR/window-night-custom-date-anchor.xml" "Custom date & time"
sleep 1
capture_palette 10b-night-date-picker night
tap_ui_label /sdcard/window-night-date-cancel.xml "$SCREENSHOT_DIR/window-night-date-cancel.xml" "CANCEL"
sleep 1
snapshot_ui window-night-reminder-after-date-cancel
assert_unchanged_ui_texts window-night-reminder-before-picker window-night-reminder-after-date-cancel
tap_ui_label /sdcard/window-night-custom-time-anchor.xml "$SCREENSHOT_DIR/window-night-custom-time-anchor.xml" "Custom date & time"
sleep 1
tap_ui_label /sdcard/window-night-date-confirm.xml "$SCREENSHOT_DIR/window-night-date-confirm.xml" "OK"
sleep 1
capture_palette 10c-night-time-picker night
tap_ui_label /sdcard/window-night-time-cancel.xml "$SCREENSHOT_DIR/window-night-time-cancel.xml" "CANCEL"
sleep 1
snapshot_ui window-night-reminder-after-time-cancel
assert_unchanged_ui_texts window-night-reminder-before-picker window-night-reminder-after-time-cancel
tap_ui_label /sdcard/window-night-reminder-close.xml "$SCREENSHOT_DIR/window-night-reminder-close.xml" "Close reminder settings"
sleep 1
tap_ui_label /sdcard/window-night-cancel-add.xml "$SCREENSHOT_DIR/window-night-cancel-add.xml" "Cancel"
sleep 1

tap_ui_label /sdcard/window-night-edit-target.xml "$SCREENSHOT_DIR/window-night-edit-target.xml" "Web_synced_task"
# A tap expands details; a long press on the same stable task location edits.
read edit_target_x edit_target_y < "$SCREENSHOT_DIR/ui-target-center.txt"
adb shell input swipe "$edit_target_x" "$edit_target_y" "$edit_target_x" "$edit_target_y" 700
sleep 2
if adb shell dumpsys input_method | grep -q 'mInputShown=true'; then
  adb shell input keyevent KEYCODE_BACK
  sleep 1
fi
capture_palette 11-night-edit night
tap_ui_label /sdcard/window-night-cancel-edit.xml "$SCREENSHOT_DIR/window-night-cancel-edit.xml" "Cancel"
sleep 1

tap_ui_label /sdcard/window-night-more.xml "$SCREENSHOT_DIR/window-night-more.xml" "More options"
sleep 1
capture_palette 12-night-overflow night
tap_ui_label /sdcard/window-night-sync-menu.xml "$SCREENSHOT_DIR/window-night-sync-menu.xml" "Sync with web"
sleep 1
capture_palette 13-night-sync-setup night
adb shell input keyevent KEYCODE_BACK
sleep 1

tap_ui_label /sdcard/window-night-help-more.xml "$SCREENSHOT_DIR/window-night-help-more.xml" "More options"
sleep 1
tap_ui_label /sdcard/window-night-help-menu.xml "$SCREENSHOT_DIR/window-night-help-menu.xml" "How it works"
sleep 1
capture_palette 14-night-help night
adb shell input keyevent KEYCODE_BACK
sleep 1

# Explicit theme choice survives process death; Auto and Day remain reachable.
adb shell am force-stop com.tj90.prioritytodo
adb shell am start -W -n com.tj90.prioritytodo/.MainActivity >/dev/null
sleep 2
capture_palette 15-night-after-restart night
tap_ui_label /sdcard/window-theme-night.xml "$SCREENSHOT_DIR/window-theme-night.xml" "Night theme"
sleep 1
tap_ui_label /sdcard/window-theme-auto.xml "$SCREENSHOT_DIR/window-theme-auto.xml" "Auto theme"
sleep 1
capture_palette 16-restored-day day

# Task rows: a seeded list with title-only, reminder, wrapped-title, overdue and details rows.
# 16b-list-rows.png is the picture of the list screen. The measured row heights land in
# rows-heights.txt so row spacing is a number, not an impression.
adb shell am force-stop com.tj90.prioritytodo
adb shell pm clear com.tj90.prioritytodo >/dev/null
rows_future_ms="$(( ($(date +%s) + 172800) * 1000 ))"
python3 - "$rows_future_ms" > /tmp/priority-todo-rows-prefs.xml <<'PY'
import json
import sys
from xml.sax.saxutils import quoteattr

future_ms = int(sys.argv[1])

def task(task_id, title, impact, effort, category=None, notes="", reminder_at=0):
    return {
        "id": task_id, "title": title, "notes": notes, "impact": impact, "effort": effort,
        "dependency": "None", "category": category, "urgent": False, "quickTask": False,
        "snoozed": False, "recurringMit": False, "completed": False,
        "createdAt": 1700000000000, "updatedAt": 1700000000000, "reminderAt": reminder_at,
        "reminderRepeatUnit": "none", "reminderRepeatEvery": 1,
    }

# Scores (impact / effort) put these in this order: the first is the hero, the rest are rows.
tasks = [
    task("ci-rows-hero", "Pay the rent", "H", "L"),
    task("ci-rows-a", "Plan the week", "M", "L"),
    task("ci-rows-b", "Book a dentist visit", "H", "M"),
    task("ci-rows-long", "Prepare the quarterly planning review and send it to every team lead before Friday",
         "H", "H", category="Work", reminder_at=1699963200000),
    task("ci-rows-reminder", "Renew the car insurance", "M", "M", category="Home", reminder_at=future_ms),
    task("ci-rows-notes", "Sort the garage shelves", "L", "M", notes="Boxes by the door go first"),
]
print("<?xml version='1.0' encoding='utf-8' standalone='yes' ?>")
print("<map>")
print("    <string name=\"tasks\">" + quoteattr(json.dumps(tasks))[1:-1] + "</string>")
print("    <string name=\"categories\">" + quoteattr(json.dumps(["Work", "Home"]))[1:-1] + "</string>")
print("</map>")
PY
adb shell run-as com.tj90.prioritytodo mkdir -p shared_prefs
adb shell "run-as com.tj90.prioritytodo sh -c 'cat > shared_prefs/priority_todo_store.xml'" \
  < /tmp/priority-todo-rows-prefs.xml
cat > /tmp/priority-todo-rows-ui.xml <<'EOF'
<?xml version='1.0' encoding='utf-8' standalone='yes' ?>
<map>
    <boolean name="onboarded_v2" value="true" />
</map>
EOF
adb shell "run-as com.tj90.prioritytodo sh -c 'cat > shared_prefs/priority_todo_ui.xml'" \
  < /tmp/priority-todo-rows-ui.xml
adb shell run-as com.tj90.prioritytodo chmod 600 shared_prefs/priority_todo_store.xml shared_prefs/priority_todo_ui.xml
adb shell am start -W -n com.tj90.prioritytodo/.MainActivity >/dev/null
sleep 3
# The hero and its large-font text fill this short screen, so scroll the list body up in steps
# until two adjacent one-line rows sit fully above the floating dock.
# Row height = the smallest container holding both a task's completion circle and its title,
# measured from the UI dump at the emulator's real density (override if set, else physical).
rows_density="$(adb shell wm density | tr -d '\r' | tail -n 1 | sed 's/[^0-9]//g')"
rows_ready=0
for attempt in 1 2 3 4 5; do
  adb shell input swipe 360 1000 360 400 400
  sleep 1
  snapshot_ui window-list-rows
  if python3 - "$SCREENSHOT_DIR/window-list-rows.xml" "$rows_density" "$SCREENSHOT_DIR/rows-heights.txt" <<'PY'
import re
import sys
import xml.etree.ElementTree as ET

dump, density, output = sys.argv[1], int(sys.argv[2]), sys.argv[3]
root = ET.parse(dump).getroot()
parents = {child: parent for parent in root.iter() for child in parent}

def bounds(node):
    return list(map(int, re.findall(r"\d+", node.attrib["bounds"])))

dock_tops = [bounds(n)[1] for n in root.iter("node") if n.attrib.get("content-desc") == "Previous list"]
assert dock_tops, "The list dock is not visible"
limit = min(dock_tops) - 40

def row_height_px(title):
    for node in root.iter("node"):
        if node.attrib.get("text") != title:
            continue
        parent = parents.get(node)
        while parent is not None:
            if any(n.attrib.get("class") == "android.widget.CheckBox" for n in parent.iter("node")):
                _, y1, _, y2 = bounds(parent)
                return (y2 - y1) if y1 >= 0 and y2 <= limit else None
            parent = parents.get(parent)
    return None

lines = []
for title in ("Plan the week", "Book a dentist visit"):
    px = row_height_px(title)
    if px is None:
        raise SystemExit(1)
    lines.append(f"{title}: {px}px = {px * 160 / density:.1f}dp")
    # One-line rows must keep 72dp so row spacing cannot silently shrink back.
    assert px * 160 / density >= 72 - 0.5, f"{title!r} row is {px * 160 / density:.1f}dp, expected at least 72dp"
# Rows with a second line of content, reported when they are fully visible in this step.
for title in ("Renew the car insurance", "Sort the garage shelves"):
    px = row_height_px(title)
    if px is not None:
        lines.append(f"{title} (with details line): {px}px = {px * 160 / density:.1f}dp")
with open(output, "w", encoding="utf-8") as destination:
    destination.write("\n".join(lines) + "\n")
print("\n".join(lines))
PY
  then
    rows_ready=1
    break
  fi
done
test "$rows_ready" = 1
adb exec-out screencap -p > "$SCREENSHOT_DIR/16b-list-rows.png"
assert_ui_labels window-list-rows "Plan the week" "Book a dentist visit"

# One more step shows the end of the list: the notes row and the last divider.
adb shell input swipe 360 1000 360 400 400
sleep 1
adb exec-out screencap -p > "$SCREENSHOT_DIR/16c-list-rows-end.png"

# Carry over overdue tasks: a reminder from 2023-11-14 shows its old date until the setting is on,
# then shows today, and both the setting and the carried date survive a restart.
adb shell am force-stop com.tj90.prioritytodo
adb shell pm clear com.tj90.prioritytodo >/dev/null
cat > /tmp/priority-todo-carry-prefs.xml <<'EOF'
<?xml version='1.0' encoding='utf-8' standalone='yes' ?>
<map>
    <string name="tasks">[{&quot;id&quot;:&quot;ci-carry-task&quot;,&quot;title&quot;:&quot;Carry_over_task&quot;,&quot;notes&quot;:&quot;&quot;,&quot;impact&quot;:&quot;H&quot;,&quot;effort&quot;:&quot;M&quot;,&quot;dependency&quot;:&quot;None&quot;,&quot;category&quot;:null,&quot;urgent&quot;:false,&quot;quickTask&quot;:false,&quot;snoozed&quot;:false,&quot;recurringMit&quot;:false,&quot;completed&quot;:false,&quot;createdAt&quot;:1700000000000,&quot;updatedAt&quot;:1700000000000,&quot;reminderAt&quot;:1699963200000,&quot;reminderRepeatUnit&quot;:&quot;none&quot;,&quot;reminderRepeatEvery&quot;:1}]</string>
    <string name="categories">[]</string>
</map>
EOF
cat > /tmp/priority-todo-carry-ui.xml <<'EOF'
<?xml version='1.0' encoding='utf-8' standalone='yes' ?>
<map>
    <boolean name="onboarded_v2" value="true" />
</map>
EOF
adb shell run-as com.tj90.prioritytodo mkdir -p shared_prefs
adb shell "run-as com.tj90.prioritytodo sh -c 'cat > shared_prefs/priority_todo_store.xml'" \
  < /tmp/priority-todo-carry-prefs.xml
adb shell "run-as com.tj90.prioritytodo sh -c 'cat > shared_prefs/priority_todo_ui.xml'" \
  < /tmp/priority-todo-carry-ui.xml
adb shell run-as com.tj90.prioritytodo chmod 600 shared_prefs/priority_todo_store.xml shared_prefs/priority_todo_ui.xml

# The app prints reminders as M/d/yy in en-US. The seeded instant is noon UTC, so it is
# 11/14/23 in every zone within eleven hours of UTC; today's date comes from the device.
carry_old_date="11/14/23"
carry_today="$(adb shell date +%m/%d/%y | tr -d '\r' | sed 's#^0##; s#/0#/#')"
test "$carry_old_date" != "$carry_today"

# assert_reminder_dates <snapshot> <present date> <absent date>: some visible text starts with the
# first date and none starts with the second.
assert_reminder_dates() {
  snapshot_ui "$1"
  python3 - "$SCREENSHOT_DIR/$1.xml" "$2" "$3" <<'PY'
import sys
import xml.etree.ElementTree as ET

path, present, absent = sys.argv[1:]
root = ET.parse(path).getroot()
labels = {value for node in root.iter("node")
          for value in (node.attrib.get("text", ""), node.attrib.get("content-desc", "")) if value}
assert any(label.startswith(present) for label in labels), \
    f"Expected a reminder starting {present!r}; visible labels: {sorted(labels)!r}"
assert not any(label.startswith(absent) for label in labels), \
    f"Expected no reminder starting {absent!r}; visible labels: {sorted(labels)!r}"
PY
}

adb shell am start -W -n com.tj90.prioritytodo/.MainActivity >/dev/null
sleep 3
assert_reminder_dates window-carry-off "$carry_old_date" "$carry_today"
adb exec-out screencap -p > "$SCREENSHOT_DIR/17-carry-over-off.png"

tap_ui_label /sdcard/window-carry-more.xml "$SCREENSHOT_DIR/window-carry-more.xml" "More options"
sleep 1
tap_ui_label /sdcard/window-carry-toggle.xml "$SCREENSHOT_DIR/window-carry-toggle.xml" "Carry over overdue tasks"
sleep 2
assert_reminder_dates window-carry-on "$carry_today" "$carry_old_date"
adb exec-out screencap -p > "$SCREENSHOT_DIR/18-carry-over-on.png"

adb shell am force-stop com.tj90.prioritytodo
adb shell am start -W -n com.tj90.prioritytodo/.MainActivity >/dev/null
sleep 3
assert_reminder_dates window-carry-restart "$carry_today" "$carry_old_date"

# Reminder notification buttons: complete or snooze from the shade, no app screen involved.
# The app stays running, so a changed list proves the open Activity reloaded the store.
# ui_has <dump> <alternatives separated by |> [prefix]: succeeds when a visible text or
# content description equals (or with prefix, starts with) one alternative, ignoring case.
ui_has() {
  python3 - "$@" <<'PY'
import sys
import xml.etree.ElementTree as ET

path, alternatives, *mode = sys.argv[1:]
wanted = [alternative.casefold() for alternative in alternatives.split("|")]
labels = {value.casefold() for node in ET.parse(path).getroot().iter("node")
          for value in (node.attrib.get("text", ""), node.attrib.get("content-desc", "")) if value}
if mode:
    found = any(label.startswith(item) for label in labels for item in wanted)
else:
    found = any(item in labels for item in wanted)
sys.exit(0 if found else 1)
PY
}

# wait_for_ui <snapshot name> <alternatives> <seconds> [prefix]: polls fresh dumps, then fails
# with every visible label so the CI log shows what the shade really held.
wait_for_ui() {
  waited=0
  while [ "$waited" -lt "$3" ]; do
    snapshot_ui "$1"
    if ui_has "$SCREENSHOT_DIR/$1.xml" "$2" ${4:+prefix}; then
      return 0
    fi
    waited=$((waited + 1))
    sleep 1
  done
  assert_ui_labels "$1" "$2"
}

assert_ui_absent() {
  snapshot_ui "$1"
  if ui_has "$SCREENSHOT_DIR/$1.xml" "$2"; then
    echo "Expected no UI label matching $2 in $1" >&2
    exit 1
  fi
}

# seed_notification_task <id> <title> <reminder epoch ms>: a fresh install holding one task.
seed_notification_task() {
  adb shell am force-stop com.tj90.prioritytodo
  adb shell pm clear com.tj90.prioritytodo >/dev/null
  cat > /tmp/priority-todo-notif-prefs.xml <<EOF
<?xml version='1.0' encoding='utf-8' standalone='yes' ?>
<map>
    <string name="tasks">[{&quot;id&quot;:&quot;$1&quot;,&quot;title&quot;:&quot;$2&quot;,&quot;notes&quot;:&quot;&quot;,&quot;impact&quot;:&quot;H&quot;,&quot;effort&quot;:&quot;M&quot;,&quot;dependency&quot;:&quot;None&quot;,&quot;category&quot;:null,&quot;urgent&quot;:false,&quot;quickTask&quot;:false,&quot;snoozed&quot;:false,&quot;recurringMit&quot;:false,&quot;completed&quot;:false,&quot;createdAt&quot;:1700000000000,&quot;updatedAt&quot;:1700000000000,&quot;reminderAt&quot;:$3,&quot;reminderRepeatUnit&quot;:&quot;none&quot;,&quot;reminderRepeatEvery&quot;:1}]</string>
    <string name="categories">[]</string>
</map>
EOF
  adb shell run-as com.tj90.prioritytodo mkdir -p shared_prefs
  adb shell "run-as com.tj90.prioritytodo sh -c 'cat > shared_prefs/priority_todo_store.xml'" \
    < /tmp/priority-todo-notif-prefs.xml
  adb shell "run-as com.tj90.prioritytodo sh -c 'cat > shared_prefs/priority_todo_ui.xml'" \
    < /tmp/priority-todo-carry-ui.xml
  adb shell run-as com.tj90.prioritytodo chmod 600 shared_prefs/priority_todo_store.xml shared_prefs/priority_todo_ui.xml
}

# start_with_reminder_soon <id> <title>: the alarm is armed when the app starts, so seed a
# reminder 30 seconds ahead on the device's own clock and start at once.
start_with_reminder_soon() {
  device_now_s="$(adb shell date +%s | tr -d '\r')"
  seed_notification_task "$1" "$2" "$(( (device_now_s + 30) * 1000 ))"
  adb shell am start -W -n com.tj90.prioritytodo/.MainActivity >/dev/null
  sleep 2
  adb shell cmd statusbar expand-notifications
}

start_with_reminder_soon ci-notif-snooze Notif_snooze_task
wait_for_ui window-notif-face-one "Snooze" 70
wait_for_ui window-notif-face-one "Mark completed" 5
adb exec-out screencap -p > "$SCREENSHOT_DIR/19-notification-actions.png"
tap_ui_label /sdcard/window-notif-snooze.xml "$SCREENSHOT_DIR/window-notif-snooze.xml" "Snooze"
wait_for_ui window-notif-face-two "Tomorrow" 10
wait_for_ui window-notif-face-two "Evening" 5
wait_for_ui window-notif-face-two "Weekend" 5
adb exec-out screencap -p > "$SCREENSHOT_DIR/20-notification-snooze-choices.png"
tap_ui_label /sdcard/window-notif-tomorrow.xml "$SCREENSHOT_DIR/window-notif-tomorrow.xml" "Tomorrow"
sleep 2
device_seconds="$(adb shell date +%s | tr -d '\r')"
device_offset="$(adb shell date +%z | tr -d '\r')"
notif_tomorrow="$(python3 - "$device_seconds" "$device_offset" <<'PY'
import sys
from datetime import datetime, timedelta, timezone

seconds, offset = int(sys.argv[1]), sys.argv[2]
zone = timezone(timedelta(hours=int(offset[:3]), minutes=int(offset[0] + offset[3:5])))
tomorrow = datetime.fromtimestamp(seconds, zone) + timedelta(days=1)
print(f"{tomorrow.month}/{tomorrow.day}/{tomorrow:%y}")
PY
)"
adb shell cmd statusbar expand-notifications
wait_for_ui window-notif-snoozed-shade "Notifications" 10
assert_ui_absent window-notif-snoozed-shade "Snooze|Mark completed"
adb shell cmd statusbar collapse
wait_for_ui window-notif-snoozed-app "$notif_tomorrow" 10 prefix
assert_ui_labels window-notif-snoozed-app "Notif_snooze_task"

start_with_reminder_soon ci-notif-done Notif_done_task
wait_for_ui window-notif-done-shade "Mark completed" 70
tap_ui_label /sdcard/window-notif-complete.xml "$SCREENSHOT_DIR/window-notif-complete.xml" "Mark completed"
sleep 2
adb shell cmd statusbar collapse
wait_for_ui window-notif-done-app "0 to go  ·  1 done" 10
assert_ui_absent window-notif-done-app "Notif_done_task"
adb shell "run-as com.tj90.prioritytodo cat shared_prefs/priority_todo_store.xml" > "$SCREENSHOT_DIR/notif-done-store.xml"
grep -q 'completed&quot;:true' "$SCREENSHOT_DIR/notif-done-store.xml"

adb shell settings put system font_scale 1.0 || true
adb shell wm size reset || true
adb shell wm density reset || true
