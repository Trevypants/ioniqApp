#!/bin/sh
# tests/split-card.sh - the split view stays on the driver's card while the car hides and shows other cards (#26).
# Runs the patched card list in Qt. The stock QHMI_RingList4G.qml is not in this repo: a stand-in holds the lines
# that the patcher looks for, around a real PathView, with a list whose rows go and come back.
# Needs qmlscene (Qt 5) and cc, else it is skipped, unless QML_LOAD_REQUIRED=1.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
QML=""
for q in ${QML_RUNNER:-} /usr/lib/qt5/bin/qmlscene qmlscene qml; do
    if command -v "$q" >/dev/null 2>&1; then QML=$q; break; fi
done
if [ -z "$QML" ] || ! command -v cc >/dev/null 2>&1; then
    [ "${QML_LOAD_REQUIRED:-0}" = 0 ] || { echo "FAIL: qmlscene or cc is missing" >&2; exit 1; }
    echo "split-card.sh: skipped (no qmlscene or cc)"; exit 0
fi
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; cat "$TMP/log" >&2 2>/dev/null || true; exit 1; }

# ---- stand-ins with the lines of the stock files ----
AW="$TMP/aw"; EU="$TMP/eu"; mkdir -p "$AW" "$EU" "$TMP/app"
cat > "$AW/QHMI_RingList.qml" <<'EOF2'
import QtQuick 2.0
Item {
    id: ring
    width: 640; height: 720
    property var myModel: null
    property alias view: myList
    function currentPluginCliched() {}
    function currentPluginPosPressed(a, x, y, i, n) {}
    function currentPluginPosReleased(a, x, y, i, n) {}
    function currentPluginPosChanged(a, x, y) {}
    PathView {
        id: myList
        anchors.fill: parent
        clip: true
        interactive: count > 1
        model: AWModel.isListReady ? ring.myModel : null
        currentIndex: AWModel.awListCurrentIndex
        preferredHighlightBegin: 0.5; preferredHighlightEnd: 0.5
        highlightRangeMode: PathView.StrictlyEnforceRange
        property bool isAnimationStarted: false
        path: Path {
            startX: 320; startY: 360 - 360 * Math.max(1, myList.count)
            PathLine { x: 320; y: 360 + 360 * Math.max(1, myList.count) }
        }
//4G
        delegate: Item {
            id: delegateItem
            width: 640; height: 720
            property string shownName: pluginName
            Loader {
                id: load
                property bool plain: true
                sourceComponent: Component { Item {
                    // Compass is replaced by our panel, as in the car
                    property bool omPanel: pluginName === "CompassPlugin"
                    property bool omShown: false
                    property bool omDay: true
                } }
            }
            property alias panel: load.item
            MouseArea {
                    onClicked: {
                        console.debug("[3] onClicked")
                        currentPluginCliched()
                    }
                    onPressed: {
                        if(!myList.moving  && (delegateItem.y < 1)&&(delegateItem.y > -1)){
                            currentPluginPosPressed(0, mouseX, mouseY, pluginID, pluginName)
                        }
                    }
                    onReleased: {
                        if(!myList.moving){
                            currentPluginPosReleased(0, mouseX, mouseY, pluginID, pluginName)
                            if((mouseX > 0) && (mouseY > 0)) {
                                AWQML_Controller.qmlSendEvent(CARD_HMIEVENTS_AW.KEY_EVT_WIDGET_RELEASED)
                            }
                        }
                    }
                    onPositionChanged: {
                        if(!myList.moving && AWModel.isPressButton){
                            currentPluginPosChanged(0, mouseX, mouseY)
                        }
                    }
                    onPressAndHold: {
                        if(true){
                            if(!myList.moving){
                                currentPluginPosReleased(0, mouseX, mouseY, pluginID, pluginName)
                            }
                        }
                    }
                    onCanceled: {
                        if(!myList.moving){
                            currentPluginPosChanged(0, 0, 0)
                            currentPluginPosReleased(0, 0, 0, pluginID, pluginName)
                        }
                    }
            }
        }
    }
}
EOF2
cat > "$TMP/4g" <<'EOF2'
        onCurrentIndexChanged: {
            if(currentIndex != AWModel.awListCurrentIndex) {
                if(isAnimationStarted) {
                    AWModel.awListCurrentIndex = myList.currentIndex
                }
            }
        }
        onMovingChanged: {
            if(!myList.moving){
                if(myList.currentIndex != AWModel.awListCurrentIndex && isAnimationStarted){
                    AWModel.awListCurrentIndex = myList.currentIndex
                }
                isAnimationStarted = false
            }
        }
        onModelChanged: {
            if(myList.count <= 1 && interactive){
                interactive = false
            }

        }
        Connections {
            target: AWModel
            onJumpDirectToIndex:
            {
                myList.positionViewAtIndex(AWModel.awListCurrentIndex, PathView.Center)
                myList.currentIndex = Qt.binding(function(){return AWModel.awListCurrentIndex})
            }
        }
EOF2
sed -e "/^\/\/4G/r $TMP/4g" -e '/^\/\/4G/d' "$AW/QHMI_RingList.qml" > "$AW/QHMI_RingList4G.qml"
printf 'import QtQuick 2.0\nItem {\n    id: root\n    Item {\n        anchors.centerIn: parent\n    }\n    Loader {\n        id: idLoader\n    }\n}\n' > "$EU/main_AW.qml"
echo 'import QtQuick 2.0' > "$EU/QHMI_PHEVWidget_ScreenMain_AW.qml"

# ---- both patchers write the same files ----
cc -O1 "$ROOT/backend/ioniq-qmlpatch.c" -o "$TMP/patcher"
"$TMP/patcher" --split "$AW" "$EU" "$TMP/out" > "$TMP/log" 2>&1 || fail "patcher"
if [ -f "$ROOT/patch/patch_qml.py" ] && command -v python3 >/dev/null 2>&1; then
    python3 "$ROOT/patch/patch_qml.py" --split "$AW" "$EU" "$TMP/out_py" > "$TMP/log" 2>&1 || fail "patch_qml.py"
    diff -r "$TMP/out" "$TMP/out_py" > "$TMP/log" || fail "patch_qml.py and ioniq-qmlpatch differ"
fi
ver=$(sed -n 's/^SPLITPATCH_VER=//p' "$TMP/out/qml_stock.sha256")
grep -q "\"\$SPLITPATCH_VER\" != \"$ver\"" "$ROOT/systemd/ioniqapp-boot.sh" || fail "the boot script does not ask for SPLITPATCH_VER $ver"

# As the car's model: the row number is kept by the car, rows are hidden and shown by the app in front
M="$TMP/import/Car"; mkdir -p "$M"
printf 'module Car\nsingleton AWModel 1.0 AWModel.qml\n' > "$M/qmldir"
cat > "$M/AWModel.qml" <<'EOF2'
pragma Singleton
import QtQuick 2.0
QtObject {
    property int awListCurrentIndex: 0
    property bool isListReady: true
    property bool isPressButton: false
    property bool parentVisible: true
    property string dayNightSuffix: "#GUI_DAY"
    signal currentAWListIndexChanged()
    signal jumpDirectToIndex()
    onAwListCurrentIndexChanged: currentAWListIndexChanged()
}
EOF2
cat > "$TMP/app/main.qml" <<'EOF2'
import QtQuick 2.0
import Car 1.0
Item {
    id: host
    width: 640; height: 720
    ListModel { id: cards }
    Loader { id: loader; anchors.fill: parent }
    property var v: loader.item ? loader.item.view : null

    property var ids: ({ NaviPlugin: 1, MediaPlugin: 2, CompassPlugin: 3, ClockPlugin: 4 })
    function fill(a) { cards.clear(); for (var i = 0; i < a.length; i++) add(i, a[i]) }
    function add(row, n) { cards.insert(row, { pluginID: ids[n], pluginName: n }) }
    function shown() {
        // the card in the middle of the screen, not the number
        for (var i = 0; i < v.children.length; i++) {
            var c = v.children[i]
            if (c.shownName && c.y > -300 && c.y < 300) return c.shownName.replace("Plugin", "") + (c.panel && c.panel.omShown ? "*" : "")
        }
        return "none"
    }
    function swipe(row) { v.isAnimationStarted = true; v.currentIndex = row; v.positionViewAtIndex(row, PathView.Center); v.movingChanged() }
    function jump(row) { AWModel.awListCurrentIndex = row; AWModel.jumpDirectToIndex() }
    // The car puts the view on its row number again after the rows changed
    function hide(row) { cards.remove(row); AWModel.jumpDirectToIndex() }
    function show(row, n) { add(row, n); AWModel.jumpDirectToIndex() }

    property var all: ["NaviPlugin", "MediaPlugin", "CompassPlugin", "ClockPlugin"]
    // [what happens, the card on the screen afterwards, name]. "*" = our panel, and it knows that it is on the screen
    property var steps: [
        [function() { fill(all); swipe(1) }, "Media", "the driver chooses Media"],
        [function() { hide(0) }, "Media", "Map hidden, Media stays"],
        [function() { show(0, "NaviPlugin") }, "Media", "Map back, Media stays"],
        [function() { swipe(2) }, "Compass*", "the driver chooses the EV panel"],
        [function() { hide(0) }, "Compass*", "Map hidden, EV panel stays"],
        [function() { hide(0) }, "Compass*", "Media hidden too"],
        [function() { show(0, "MediaPlugin"); show(0, "NaviPlugin") }, "Compass*", "both back at once"],
        [function() { hide(3) }, "Compass*", "last row hidden"],
        [function() { show(3, "ClockPlugin") }, "Compass*", "last row back"],
        [function() { AWModel.isListReady = false; AWModel.isListReady = true }, "Compass*", "list loaded again"],
        [function() { AWModel.isListReady = false; cards.remove(0); AWModel.isListReady = true }, "Compass*", "list loaded again without Map"],
        [function() { show(0, "NaviPlugin") }, "Compass*", "Map back after that"],
        [function() { cards.remove(0); AWModel.awListCurrentIndex = 1 }, "Compass*", "the car corrects its number itself"],
        [function() { show(0, "NaviPlugin") }, "Compass*", "and Map comes back"],
        [function() { cards.remove(0); AWModel.awListCurrentIndex = 0 }, "Compass*", "the car goes to the first card with the rows"],
        [function() { add(0, "NaviPlugin"); AWModel.awListCurrentIndex = 0 }, "Compass*", "and again when Map is back"],
        [function() { swipe(1) }, "Media", "Media again"],
        [function() { hide(1) }, "!Media", "the chosen card itself is hidden"],
        [function() { show(1, "MediaPlugin") }, "Media", "it comes back with its row"],
        [function() { hide(1) }, "!Media", "hidden again"],
        [function() { swipe(2) }, "Clock", "a swipe while it is hidden counts"],
        [function() { show(1, "MediaPlugin") }, "Clock", "so it stays when Media is back"],
        [function() { swipe(3); hide(3) }, "!Clock", "the last card is chosen and hidden"],
        [function() { hide(0) }, "!Clock", "it stays away, something is shown"],
        [function() { fill(all); AWModel.jumpDirectToIndex() }, "Clock", "all rows new"],
        [function() { jump(0) }, "Navi", "the car jumps on purpose"],
        [function() { hide(1) }, "Navi", "and that stays when rows change later"],
        [function() { show(1, "MediaPlugin") }, "Navi", "also when they come back"],
        [function() { AWModel.awListCurrentIndex = 2 }, "Compass*", "the car changes the number on purpose"],
        [function() { hide(0) }, "Compass*", "and that stays too"],
        [function() { swipe(0); show(0, "NaviPlugin") }, "Media", "rows change right after a swipe"],
        [function() { hide(0); show(0, "NaviPlugin"); hide(0); show(0, "NaviPlugin") }, "Media", "quick changes"],
        [function() { cards.clear() }, "none", "no card at all"],
        [function() { fill(all) }, "Media", "and all back"]
    ]
    property int n: -1
    property int writes: 0
    Connections { target: AWModel; onAwListCurrentIndexChanged: host.writes++ }
    Timer {
        interval: 450; repeat: true; running: true; triggeredOnStart: true
        onTriggered: {
            if (host.n < 0) { host.fill(host.all); loader.source = "QHMI_RingList4G.qml"; loader.item.myModel = cards; host.n = 0; return }
            if (host.n > 0) {
                var s = host.steps[host.n - 1], got = host.shown(), ok = s[1][0] === "!" ? got !== "none" && got !== s[1].slice(1) : got === s[1]
                console.log("CHECK " + (ok && host.writes < 9 ? "ok" : "bad") + " " + s[2] + " [" + got + "] row " + AWModel.awListCurrentIndex + ", " + host.writes + " writes")
            }
            if (host.n === host.steps.length) { Qt.quit(); return }
            host.writes = 0
            host.steps[host.n++][0]()
        }
    }
}
EOF2

run() {  # label, file, checks
    # in the car AWModel is a name that every file knows
    sed 's/^import QtQuick 2.0$/&\nimport Car 1.0/' "$2" > "$TMP/app/QHMI_RingList4G.qml"
    QT_QPA_PLATFORM=offscreen QT_QUICK_BACKEND=software QT_LOGGING_TO_CONSOLE=1 QT_FORCE_STDERR_LOGGING=1 LC_ALL=C.UTF-8 \
        "$QML" -I "$TMP/import" "$TMP/app/main.qml" > "$TMP/log" 2>&1 &
    pid=$!; i=0
    while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 60 ]; do sleep 1; i=$((i + 1)); done
    if [ "$i" = 60 ]; then kill "$pid" 2>/dev/null || true; fail "$1: did not end"; fi
    wait "$pid" || fail "$1: exit code"
    ! grep -q 'CHECK bad' "$TMP/log" || fail "$1"
    [ "$(grep -c 'CHECK ok' "$TMP/log")" = "$3" ] || fail "$1: not every check ran"
    ! grep -E 'Error|is not a type|Cannot|Unable|non-existent|is overridden|Duplicate|loop detected' "$TMP/log" || fail "$1: QML errors"
}
run "driver's card" "$TMP/out/QHMI_RingList4G.qml" 34
echo "split-card.sh: ALL PASS ($QML)"
