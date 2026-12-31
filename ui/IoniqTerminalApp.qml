import QtQuick 2.3
import HMIEVENTS 1.0
import "I18n.js" as I18n
import "Vehicle.js" as Vehicle
import "Theme.js" as Theme

/*
 * IoniqTerminalApp.qml - Straightforward PTY Terminal app for Hyundai Gen5W_L (1920x720, Qt 5.4).
 * Matches OOTB Hyundai eco3.0 chrome (Day/Night title bar, HKMC_FONT, OEM beep) with a crisp
 * full-color VT100/ANSI terminal canvas powered by ioniqtermd (127.0.0.1:8788), quick terminal
 * keys, and live-keystroke slide-up touch keyboard.
 * Pure QtQuick 2.3 + ES5 JavaScript.
 */
Rectangle {
    id: termRoot
    width: 1920
    height: 720

    property bool isDay: (typeof AppHomeModel !== "undefined" && AppHomeModel.dayLightSuffix === "#GUI_DAY")

    property string appLang: "en"
    function t(text) {
        return I18n.translate(appLang, text, Array.prototype.slice.call(arguments, 1));
    }

    property bool smallScreen: Vehicle.isSmallScreen(Qt.application.arguments)
    function fs(px) { return Vehicle.fontSize(px, smallScreen); }

    // initialBrand is seeded by HomeScreen Loader onLoaded (and refreshed from disk in readBrandOnce())
    property string initialBrand: "hyundai"
    property string activeBrand: initialBrand
    property bool isKia: activeBrand === "kia" || activeBrand === "kia_blue"

    // Centralized palette (edit ui/Theme.js to change colors globally)
    property var th: Theme.palette(activeBrand, isDay)
    property string cBg:            th.bg
    property string cTitleBg:       th.titleBg
    property string cDivider:       th.divider
    property string cDividerStrong: th.dividerStrong
    property string cBtnBg:         th.btnBg
    property string cBtnBorder:     th.btnBorder
    property string cBtnPressed:    th.btnPressed
    property string cText:          th.text
    property string cTextSub:       th.textSub
    property string cAccent:        th.accent
    property string cAccentPressed: th.accentPressed
    property string cTeal:          th.teal
    property string cWarn:          th.warn
    property string cDanger:        th.danger

    // Terminal surface colors
    property string cTermBg:        th.termBg
    property string cTermFg:        th.termFg
    property string cKeyBg:         th.keyBg
    property string cKeyFuncBg:     th.keyFuncBg
    property string cKeyBorder:     th.keyBorder

    FontLoader {
        id: monoFont
        source: "file:///usr/share/fonts/ttf/LiberationMono-Regular.ttf"
    }

    color: cBg
    signal closeRequested()

    property string termApi: "http://127.0.0.1:8788"
    property bool daemonOnline: false
    property bool shellAlive: false
    property int lastSeq: 0
    property string screenHtml: ""
    property int termCols: 120
    property int termRows: 20
    property int scrollOff: 0
    property int scrollMax: 0

    property bool kbOpen: true
    property bool shifted: false
    property bool symMode: false
    property bool ctrlArmed: false

    property var rowsLower: [
        ["1","2","3","4","5","6","7","8","9","0","-","="],
        ["q","w","e","r","t","y","u","i","o","p","/","\\"],
        ["a","s","d","f","g","h","j","k","l",";","'","."],
        ["z","x","c","v","b","n","m",",","|","~","_","?"]
    ]
    property var rowsUpper: [
        ["!","@","#","$","%","^","&","*","(",")","_","+"],
        ["Q","W","E","R","T","Y","U","I","O","P","[","]"],
        ["A","S","D","F","G","H","J","K","L",":","\"",">"],
        ["Z","X","C","V","B","N","M","<","{","}","`","!"]
    ]

    function currentRows() {
        return (shifted || symMode) ? rowsUpper : rowsLower;
    }

    function playBeep() {
        if (typeof QML_Handler !== "undefined") {
            QML_Handler.qmlSendEvtKey(HMIEVENTS.EVT_HOME_SOUND_BEEP_PLAY);
        }
    }

    // Block touches from falling through to Home Grid
    MouseArea {
        anchors.fill: parent
        onClicked: {}
    }

    function hexEncodeRaw(str) {
        var out = "";
        for (var i = 0; i < str.length; i++) {
            var c = str.charCodeAt(i);
            if ((c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c === 45 || c === 95 || c === 46) {
                out += str.charAt(i);
            } else {
                var h = c.toString(16).toUpperCase();
                if (h.length < 2) h = "0" + h;
                out += "%" + h;
            }
        }
        return out;
    }

    property bool isDestroyed: false
    property string inputQueue: ""
    property bool inputInFlight: false
    property var inputXhr: null
    property var pollXhr: null
    property bool pollInFlight: false
    property bool pollPending: false

    function sendRaw(str) {
        if (!str || isDestroyed) return;
        inputQueue += str;
        flushInputQueue();
    }

    function flushInputQueue() {
        if (inputInFlight || inputQueue.length === 0 || isDestroyed) return;
        var chunk = inputQueue;
        inputQueue = "";
        inputInFlight = true;
        var xhr = new XMLHttpRequest();
        inputXhr = xhr;
        var settled = false;
        inputWatchdog.restart();
        xhr.open("POST", termApi + "/api/term/input");
        xhr.setRequestHeader("Content-Type", "application/x-www-form-urlencoded");
        xhr.onreadystatechange = function() {
            if (isDestroyed || settled) return;
            if (xhr.readyState === XMLHttpRequest.DONE) {
                settled = true;
                inputWatchdog.stop();
                inputInFlight = false;
                inputXhr = null;
                if (xhr.status === 200) {
                    daemonOnline = true;
                    pollScreen(false);
                }
                if (inputQueue.length > 0) flushInputQueue();
            }
        };
        xhr.send("data=" + hexEncodeRaw(chunk));
    }

    Timer {
        id: inputWatchdog
        interval: 4000
        repeat: false
        onTriggered: {
            if (inputInFlight) {
                if (inputXhr) { try { inputXhr.abort(); } catch (e) {} inputXhr = null; }
                inputInFlight = false;
                if (inputQueue.length > 0 && !isDestroyed) flushInputQueue();
            }
        }
    }

    function sendKeyChar(ch) {
        playBeep();
        if (ctrlArmed) {
            ctrlArmed = false;
            var code = ch.toUpperCase().charCodeAt(0);
            if (code >= 64 && code <= 95) {
                sendRaw(String.fromCharCode(code - 64));
                return;
            }
        }
        sendRaw(ch);
        if (shifted) shifted = false;
    }

    function resizePty() {
        if (isDestroyed) return;
        var cols = 122;
        var rows = kbOpen ? 9 : 21;
        termCols = cols;
        termRows = rows;
        var xhr = new XMLHttpRequest();
        xhr.open("POST", termApi + "/api/term/resize");
        xhr.setRequestHeader("Content-Type", "application/x-www-form-urlencoded");
        xhr.onreadystatechange = function() {
            if (isDestroyed) return;
            if (xhr.readyState === XMLHttpRequest.DONE && xhr.status === 200) {
                pollScreen(true);
            }
        };
        xhr.send("cols=" + cols + "&rows=" + rows);
    }

    function resetShell() {
        if (isDestroyed) return;
        playBeep();
        inputQueue = "";
        scrollOff = 0;
        scrollMax = 0;
        var xhr = new XMLHttpRequest();
        xhr.open("POST", termApi + "/api/term/reset");
        xhr.onreadystatechange = function() {
            if (isDestroyed) return;
            if (xhr.readyState === XMLHttpRequest.DONE) {
                lastSeq = 0;
                resizePty();
            }
        };
        xhr.send("");
    }

    function postScroll(body) {
        if (isDestroyed) return;
        var xhr = new XMLHttpRequest();
        xhr.open("POST", termApi + "/api/term/scroll");
        xhr.setRequestHeader("Content-Type", "application/x-www-form-urlencoded");
        xhr.onreadystatechange = function() {
            if (isDestroyed) return;
            if (xhr.readyState === XMLHttpRequest.DONE && xhr.status === 200) {
                try {
                    var d = JSON.parse(xhr.responseText);
                    if (d && d.ok) {
                        if (typeof d.scroll_off === "number") scrollOff = d.scroll_off;
                        if (typeof d.scroll_max === "number") scrollMax = d.scroll_max;
                    }
                } catch (e) {}
                pollScreen(true);
            }
        };
        xhr.send(body);
    }

    function scrollBy(delta) {
        if (!delta || isDestroyed) return;
        postScroll("delta=" + delta);
    }

    function scrollBottom() {
        if (isDestroyed) return;
        postScroll("reset=1");
    }

    function pollScreen(force) {
        if (isDestroyed) return;
        if (pollInFlight) {
            if (force) pollPending = true;
            return;
        }
        pollInFlight = true;
        pollPending = false;
        var xhr = new XMLHttpRequest();
        pollXhr = xhr;
        var settled = false;
        pollWatchdog.restart();
        var q = force ? 0 : lastSeq;
        xhr.open("GET", termApi + "/api/term/screen?since=" + q);
        xhr.onreadystatechange = function() {
            if (isDestroyed || settled) return;
            if (xhr.readyState === XMLHttpRequest.DONE) {
                settled = true;
                pollWatchdog.stop();
                pollInFlight = false;
                pollXhr = null;
                if (xhr.status === 200) {
                    daemonOnline = true;
                    try {
                        var d = JSON.parse(xhr.responseText);
                        if (d && d.ok) {
                            shellAlive = !!d.alive;
                            if (typeof d.scroll_off === "number") scrollOff = d.scroll_off;
                            if (typeof d.scroll_max === "number") scrollMax = d.scroll_max;
                            if (d.changed && typeof d.html === "string") {
                                var nseq = d.seq || 0;
                                if (force || nseq >= lastSeq) {
                                    lastSeq = nseq || lastSeq;
                                    screenHtml = d.html;
                                }
                            }
                        }
                    } catch (e) {}
                } else {
                    daemonOnline = false;
                }
                if (pollPending && !isDestroyed) {
                    pollPending = false;
                    pollScreen(true);
                }
            }
        };
        xhr.send(null);
    }

    Timer {
        id: pollWatchdog
        interval: 4000
        repeat: false
        onTriggered: {
            if (pollInFlight) {
                if (pollXhr) { try { pollXhr.abort(); } catch (e) {} pollXhr = null; }
                pollInFlight = false;
                daemonOnline = false;
            }
        }
    }

    Timer {
        id: termPollTimer
        interval: 150
        repeat: true
        running: termRoot.visible && !(typeof AppHomeModel !== "undefined" && AppHomeModel.isAtOtherApp)
        onTriggered: pollScreen(false)
    }

    function readLangOnce() {
        var xhr = new XMLHttpRequest();
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE) return;
            var txt = "" + xhr.responseText;
            var m = /(^|\n)LANG=([a-z]+)/.exec(txt);
            if (m && I18n.isSupported(m[2])) {
                appLang = m[2];
                return;
            }
            var dm = /(^|\n)DETECTED_LANG=([a-z]+)/.exec(txt);
            if (dm && I18n.isSupported(dm[2])) appLang = dm[2];
        };
        try { xhr.open("GET", "file:///rw_data/ioniqapp/settings.conf", true); xhr.send(null); } catch (e) {}
    }

    function readBrandOnce() {
        var xhr = new XMLHttpRequest();
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE) return;
            var b = ("" + xhr.responseText).replace(/\s+/g, "").toLowerCase();
            if (b === "kia" || b === "kia_blue" || b === "genesis" || b === "hyundai") initialBrand = b;
        };
        try { xhr.open("GET", "file:///rw_data/ioniqapp/brand", true); xhr.send(null); } catch (e) {}
    }

    onVisibleChanged: {
        if (visible) {
            readLangOnce();
            readBrandOnce();
        }
    }

    Component.onCompleted: {
        readLangOnce();
        readBrandOnce();
        resizePty();
        pollScreen(true);
    }

    Component.onDestruction: {
        isDestroyed = true;
        termPollTimer.stop();
        pollWatchdog.stop();
        inputWatchdog.stop();
        if (pollXhr) { try { pollXhr.abort(); } catch (e) {} pollXhr = null; }
        if (inputXhr) { try { inputXhr.abort(); } catch (e) {} inputXhr = null; }
    }

    // =========================================================================
    // OEM TITLE BAR (y: 90..180, height: 90px)
    // =========================================================================
    Rectangle {
        id: titleBar
        x: 0; y: 90; width: 1920; height: 90
        color: cTitleBg
        z: 10

        Rectangle {
            anchors.top: parent.top; anchors.left: parent.left; anchors.right: parent.right
            height: 1; color: cDivider
        }

        // Left OEM Title Buttons
        Row {
            anchors.left: parent.left; anchors.leftMargin: 16
            anchors.verticalCenter: parent.verticalCenter
            spacing: 10

            Rectangle {
                width: 174; height: 68; radius: 14
                color: homeMa.pressed ? cBtnPressed : cBtnBg
                border.color: homeMa.pressed ? cAccent : cBtnBorder
                border.width: 1
                Text {
                    anchors.centerIn: parent
                    text: "<  " + t("Home")
                    color: homeMa.pressed ? cAccent : cText
                    font.family: "HKMC_FONT_R"
                    font.pixelSize: 32
                    width: parent.width - 16; height: parent.height
                    horizontalAlignment: Text.AlignHCenter; verticalAlignment: Text.AlignVCenter
                    fontSizeMode: Text.HorizontalFit; minimumPixelSize: 18
                }
                MouseArea {
                    id: homeMa; anchors.fill: parent
                    onClicked: { playBeep(); termRoot.closeRequested(); }
                }
            }

            Rectangle {
                width: 168; height: 68; radius: 14
                color: rstMa.pressed ? cBtnPressed : cBtnBg
                border.color: rstMa.pressed ? cAccent : cBtnBorder
                border.width: 1
                Text {
                    anchors.centerIn: parent
                    text: t("Reset")
                    color: rstMa.pressed ? cAccent : cText
                    font.family: "HKMC_FONT_R"
                    font.pixelSize: 30
                    width: parent.width - 16; height: parent.height
                    horizontalAlignment: Text.AlignHCenter; verticalAlignment: Text.AlignVCenter
                    fontSizeMode: Text.HorizontalFit; minimumPixelSize: 18
                }
                MouseArea {
                    id: rstMa; anchors.fill: parent
                    onClicked: resetShell()
                }
            }
        }

        // Centered OEM Bold Title
        Row {
            anchors.centerIn: parent
            spacing: 14
            Text {
                text: t("Terminal")
                color: cText
                font.family: "HKMC_FONT_B"
                font.pixelSize: 42
                anchors.verticalCenter: parent.verticalCenter
            }
            Rectangle {
                width: 12; height: 12; radius: 6
                anchors.verticalCenter: parent.verticalCenter
                color: !daemonOnline ? cDanger : (shellAlive ? cTeal : cWarn)
            }
        }

        // Right OEM Action Buttons: Scrollback + Keyboard toggle
        Row {
            anchors.right: parent.right; anchors.rightMargin: 16
            anchors.verticalCenter: parent.verticalCenter
            spacing: 10

            Rectangle {
                visible: scrollOff > 0
                width: 184; height: 68; radius: 14
                color: botMa.pressed ? cAccentPressed : cAccent
                Text {
                    anchors.centerIn: parent
                    text: t("Bottom") + " (-" + scrollOff + ")"
                    color: "#FFFFFF"
                    font.family: "HKMC_FONT_B"
                    font.pixelSize: 24
                    width: parent.width - 16; height: parent.height
                    horizontalAlignment: Text.AlignHCenter; verticalAlignment: Text.AlignVCenter
                    fontSizeMode: Text.HorizontalFit; minimumPixelSize: 18
                }
                MouseArea {
                    id: botMa; anchors.fill: parent
                    onClicked: {
                        playBeep();
                        scrollBottom();
                    }
                }
            }

            Rectangle {
                width: 104; height: 68; radius: 14
                opacity: scrollOff < scrollMax ? 1.0 : 0.45
                color: pgUpMa.pressed ? cBtnPressed : cBtnBg
                border.color: pgUpMa.pressed ? cAccent : cBtnBorder
                border.width: 1
                Text {
                    anchors.centerIn: parent
                    text: t("PgUp")
                    color: pgUpMa.pressed ? cAccent : cText
                    font.family: "HKMC_FONT_R"
                    font.pixelSize: 26
                    width: parent.width - 12; height: parent.height
                    horizontalAlignment: Text.AlignHCenter; verticalAlignment: Text.AlignVCenter
                    fontSizeMode: Text.HorizontalFit; minimumPixelSize: 18
                }
                MouseArea {
                    id: pgUpMa; anchors.fill: parent
                    onClicked: {
                        if (scrollOff >= scrollMax) return;
                        playBeep();
                        scrollBy(kbOpen ? 6 : 14);
                    }
                }
            }

            Rectangle {
                width: 104; height: 68; radius: 14
                opacity: scrollOff > 0 ? 1.0 : 0.45
                color: pgDnMa.pressed ? cBtnPressed : cBtnBg
                border.color: pgDnMa.pressed ? cAccent : cBtnBorder
                border.width: 1
                Text {
                    anchors.centerIn: parent
                    text: t("PgDn")
                    color: pgDnMa.pressed ? cAccent : cText
                    font.family: "HKMC_FONT_R"
                    font.pixelSize: 26
                    width: parent.width - 12; height: parent.height
                    horizontalAlignment: Text.AlignHCenter; verticalAlignment: Text.AlignVCenter
                    fontSizeMode: Text.HorizontalFit; minimumPixelSize: 18
                }
                MouseArea {
                    id: pgDnMa; anchors.fill: parent
                    onClicked: {
                        if (scrollOff <= 0) return;
                        playBeep();
                        scrollBy(-(kbOpen ? 6 : 14));
                    }
                }
            }

            Rectangle {
                width: 210; height: 68; radius: 14
                color: kbTogMa.pressed ? cBtnPressed : (kbOpen ? cBtnPressed : cBtnBg)
                border.color: kbOpen ? cAccent : cBtnBorder
                border.width: kbOpen ? 2 : 1
                Text {
                    anchors.centerIn: parent
                    text: kbOpen ? t("Hide Keys") : t("Keyboard")
                    color: kbOpen ? cAccent : cText
                    font.family: "HKMC_FONT_R"
                    font.pixelSize: 28
                    width: parent.width - 16; height: parent.height
                    horizontalAlignment: Text.AlignHCenter; verticalAlignment: Text.AlignVCenter
                    fontSizeMode: Text.HorizontalFit; minimumPixelSize: 18
                }
                MouseArea {
                    id: kbTogMa; anchors.fill: parent
                    onClicked: {
                        playBeep();
                        kbOpen = !kbOpen;
                        resizePty();
                    }
                }
            }
        }

        Rectangle {
            anchors.bottom: parent.bottom; anchors.left: parent.left; anchors.right: parent.right
            height: 2; color: cDividerStrong
        }
    }

    // =========================================================================
    // TERMINAL VIEWPORT (y: 180 .. above quick-bar/keyboard)
    // =========================================================================
    Rectangle {
        id: termViewport
        x: 16
        y: 188
        width: 1888
        height: kbOpen ? 210 : 466
        radius: 12
        color: cTermBg
        border.color: cDividerStrong
        border.width: 2
        clip: true

        Text {
            id: termText
            anchors.fill: parent
            anchors.leftMargin: 16
            anchors.rightMargin: 16
            anchors.topMargin: 8
            anchors.bottomMargin: 8
            textFormat: Text.RichText
            text: screenHtml.length > 0 ? screenHtml : ("<span style=\"color:" + th.termConnecting + ";\">" + t("Connecting to terminal daemon (127.0.0.1:8788)...") + "</span>")
            color: cTermFg
            font.family: monoFont.status === FontLoader.Ready ? monoFont.name : "monospace"
            font.pixelSize: 18
            lineHeight: 1.05
            wrapMode: Text.NoWrap
        }

        MouseArea {
            anchors.fill: parent
            property real dragStartY: 0
            property real dragLastY: 0
            property real dragAccum: 0
            property bool dragMoved: false
            onPressed: {
                dragStartY = mouse.y;
                dragLastY = mouse.y;
                dragAccum = 0;
                dragMoved = false;
            }
            onPositionChanged: {
                var step = mouse.y - dragLastY;
                dragLastY = mouse.y;
                if (Math.abs(mouse.y - dragStartY) >= 12) dragMoved = true;
                if (dragMoved) {
                    dragAccum += step;
                    var rows = 0;
                    if (dragAccum >= 22) {
                        rows = Math.floor(dragAccum / 22);
                        dragAccum -= rows * 22;
                    } else if (dragAccum <= -22) {
                        rows = Math.ceil(dragAccum / 22);
                        dragAccum -= rows * 22;
                    }
                    if (rows !== 0) scrollBy(rows);
                }
            }
            onReleased: {
                if (!dragMoved && !kbOpen) {
                    playBeep();
                    kbOpen = true;
                    resizePty();
                }
            }
        }
    }

    // =========================================================================
    // QUICK TERMINAL KEYS BAR (always accessible!)
    // =========================================================================
    Row {
        id: quickBar
        x: 16
        y: kbOpen ? 404 : 660
        width: 1888
        height: 50
        spacing: 8

        Repeater {
            model: [
                { lbl: "Ctrl+C", raw: "\x03", w: 112 },
                { lbl: "Tab",    raw: "\t",   w: 92  },
                { lbl: "Esc",    raw: "\x1b", w: 88  },
                { lbl: "Up",     raw: "\x1b[A", w: 82 },
                { lbl: "Down",   raw: "\x1b[B", w: 94 },
                { lbl: "Left",   raw: "\x1b[D", w: 86 },
                { lbl: "Right",  raw: "\x1b[C", w: 94 },
                { lbl: "Ctrl+D", raw: "\x04", w: 110 },
                { lbl: "clear",  raw: "clear\r", w: 104 },
                { lbl: "ls -la", raw: "ls -la\r", w: 116 },
                { lbl: "df -h",  raw: "df -h\r", w: 108 },
                { lbl: "ps",     raw: "ps -ef | head -15\r", w: 94 },
                { lbl: "uname -a", raw: "uname -a\r", w: 150 },
                { lbl: "ip a",   raw: "ip -4 a\r", w: 106 },
                { lbl: "Enter",  raw: "\r", w: 160, accent: true }
            ]
            delegate: Rectangle {
                width: modelData.w
                height: 48
                radius: 9
                color: qMa.pressed ? (modelData.accent ? cAccentPressed : cBtnPressed) : (modelData.accent ? cAccent : cKeyFuncBg)
                border.color: modelData.accent ? cAccent : cKeyBorder
                border.width: 1
                Text {
                    anchors.centerIn: parent
                    text: modelData.lbl === "Enter" ? t("Enter") : modelData.lbl
                    color: modelData.accent ? "#FFFFFF" : cText
                    font.family: modelData.accent ? "HKMC_FONT_B" : "HKMC_FONT_R"
                    font.pixelSize: fs(22)
                    width: parent.width - 16
                    height: parent.height
                    horizontalAlignment: Text.AlignHCenter
                    verticalAlignment: Text.AlignVCenter
                    fontSizeMode: Text.HorizontalFit
                    minimumPixelSize: 19
                }
                MouseArea {
                    id: qMa; anchors.fill: parent
                    onClicked: {
                        playBeep();
                        sendRaw(modelData.raw);
                    }
                }
            }
        }
    }

    // =========================================================================
    // COMPACT LIVE-KEYSTROKE TERMINAL KEYBOARD (y: 460..714, height: 254px)
    // =========================================================================
    Rectangle {
        id: kbPanel
        visible: kbOpen
        x: 16
        y: 460
        width: 1888
        height: 252
        radius: 12
        color: cTitleBg
        border.color: cDividerStrong
        border.width: 1

        Column {
            anchors.fill: parent
            anchors.margins: 8
            spacing: 6

            Repeater {
                model: 4
                delegate: Row {
                    id: kRow
                    property int rIdx: index
                    width: parent.width
                    height: 43
                    spacing: 6

                    Repeater {
                        model: 12
                        delegate: Rectangle {
                            property string kCh: termRoot.currentRows()[kRow.rIdx][index]
                            width: Math.floor((kRow.width - 11 * 6) / 12)
                            height: 43
                            radius: 8
                            color: kMa.pressed ? cBtnPressed : cKeyBg
                            border.color: kMa.pressed ? cAccent : cKeyBorder
                            border.width: 1
                            Text {
                                anchors.centerIn: parent
                                text: kCh
                                color: kMa.pressed ? cAccent : cText
                                font.family: "HKMC_FONT_R"
                                font.pixelSize: fs(24)
                                width: parent.width - 16
                                height: parent.height
                                horizontalAlignment: Text.AlignHCenter
                                verticalAlignment: Text.AlignVCenter
                                fontSizeMode: Text.HorizontalFit
                                minimumPixelSize: 21
                            }
                            MouseArea {
                                id: kMa; anchors.fill: parent
                                onClicked: sendKeyChar(kCh)
                            }
                        }
                    }
                }
            }

            // Bottom modifier row: Shift, Ctrl, Space, Backspace, Enter
            Row {
                width: parent.width
                height: 44
                spacing: 8

                Rectangle {
                    width: 180; height: 44; radius: 8
                    color: (shifted || symMode) ? cBtnPressed : cKeyFuncBg
                    border.color: (shifted || symMode) ? cAccent : cKeyBorder
                    border.width: (shifted || symMode) ? 2 : 1
                    Text {
                        anchors.centerIn: parent
                        text: symMode ? "Sym LOCK" : (shifted ? "Shift ON" : "Shift / Sym")
                        color: (shifted || symMode) ? cAccent : cText
                        font.family: "HKMC_FONT_R"; font.pixelSize: fs(22); width: parent.width - 16; height: parent.height; horizontalAlignment: Text.AlignHCenter; verticalAlignment: Text.AlignVCenter; fontSizeMode: Text.HorizontalFit; minimumPixelSize: 19
                    }
                    MouseArea {
                        property bool held: false
                        anchors.fill: parent
                        onPressed: held = false
                        onPressAndHold: { held = true; playBeep(); symMode = !symMode; shifted = false; }
                        onClicked: {
                            if (held) { held = false; return; }
                            playBeep(); shifted = !shifted; symMode = false;
                        }
                    }
                }

                Rectangle {
                    width: 150; height: 44; radius: 8
                    color: ctrlArmed ? cBtnPressed : cKeyFuncBg
                    border.color: ctrlArmed ? cAccent : cKeyBorder
                    border.width: ctrlArmed ? 2 : 1
                    Text {
                        anchors.centerIn: parent
                        text: ctrlArmed ? "Ctrl ON" : "Ctrl"
                        color: ctrlArmed ? cAccent : cText
                        font.family: "HKMC_FONT_R"; font.pixelSize: fs(22); width: parent.width - 16; height: parent.height; horizontalAlignment: Text.AlignHCenter; verticalAlignment: Text.AlignVCenter; fontSizeMode: Text.HorizontalFit; minimumPixelSize: 19
                    }
                    MouseArea {
                        anchors.fill: parent
                        onClicked: { playBeep(); ctrlArmed = !ctrlArmed; }
                    }
                }

                Rectangle {
                    width: parent.width - 180 - 150 - 220 - 240 - 32
                    height: 44; radius: 8
                    color: spMa.pressed ? cBtnPressed : cKeyBg
                    border.color: spMa.pressed ? cAccent : cKeyBorder
                    border.width: 1
                    Text {
                        anchors.centerIn: parent
                        text: t("Space")
                        color: cTextSub
                        font.family: "HKMC_FONT_R"; font.pixelSize: fs(22); width: parent.width - 16; height: parent.height; horizontalAlignment: Text.AlignHCenter; verticalAlignment: Text.AlignVCenter; fontSizeMode: Text.HorizontalFit; minimumPixelSize: 19
                    }
                    MouseArea {
                        id: spMa; anchors.fill: parent
                        onClicked: sendKeyChar(" ")
                    }
                }

                Rectangle {
                    width: 220; height: 44; radius: 8
                    color: bsMa.pressed ? cBtnPressed : cKeyFuncBg
                    border.color: bsMa.pressed ? cAccent : cKeyBorder
                    border.width: 1
                    Text {
                        anchors.centerIn: parent
                        text: t("Backspace")
                        color: cText
                        font.family: "HKMC_FONT_R"; font.pixelSize: fs(22); width: parent.width - 16; height: parent.height; horizontalAlignment: Text.AlignHCenter; verticalAlignment: Text.AlignVCenter; fontSizeMode: Text.HorizontalFit; minimumPixelSize: 19
                    }
                    MouseArea {
                        id: bsMa; anchors.fill: parent
                        onClicked: { playBeep(); sendRaw("\x7f"); }
                    }
                }

                Rectangle {
                    width: 240; height: 44; radius: 8
                    color: entMa.pressed ? cAccentPressed : cAccent
                    Text {
                        anchors.centerIn: parent
                        text: t("Enter")
                        color: "#FFFFFF"
                        font.family: "HKMC_FONT_B"; font.pixelSize: fs(24); width: parent.width - 16; height: parent.height; horizontalAlignment: Text.AlignHCenter; verticalAlignment: Text.AlignVCenter; fontSizeMode: Text.HorizontalFit; minimumPixelSize: 21
                    }
                    MouseArea {
                        id: entMa; anchors.fill: parent
                        onClicked: { playBeep(); sendRaw("\r"); }
                    }
                }
            }
        }
    }
}
