import QtQuick 2.0

// Subtle, non-blocking bottom pill on Home while CarPlay or Android Auto is connecting.
// Loaded by the patched Home screen, which calls tapped(id) and binds homeGone.
// Shown ONLY:
//  - after a tap on the CarPlay / Android Auto tile (itemID 8 or 9) that still shows Home after 0.6 s
//  - when an active mid-drive CarPlay session breaks off (phase === 3): auto-reopens CarPlay when ready
// During untapped background cold-boot connecting (phase 1/2), Home stays untouched and only the
// Status Bar CarPlay button blinks. No full-screen background or touch-blocking MouseArea.
Item {
    id: page
    property bool homeGone: false
    property bool bridgeInstalled: true
    property int tapId: 0           // 8 = Android Auto, 9 = CarPlay, 0 = no tap is open
    property int phase: 0           // 1 = opening, 2 = phone did not answer, 3 = mid-drive break-off
    property int stage: 0           // 0 = no phone, 1 = found, 2 = Wi-Fi details, 3 = session is on
    property int seconds: 0
    property bool closed: false     // by the driver or the time limit, until the next tap/drop
    property var words: ({})
    property bool shown: !homeGone && !closed && bridgeInstalled && (phase === 3 || linger.running || ((tapId === 8 || tapId === 9) && !tapDelay.running))
    readonly property int limit: 60

    function say(key, english) { return words && words[key] ? "" + words[key] : english }
    function stageLabel() {
        if (stage >= 3) return say("picture", "Waiting for the picture from the phone")
        if (stage >= 1) return say("link", "Connecting over Wi-Fi")
        return say("phone", "Looking for the phone")
    }
    function hintLabel() {
        if (phase === 3 && seconds < 20) return say("lost", "The connection broke off. CarPlay comes back by itself.")
        if (phase === 2 || (stage === 3 && seconds >= 12)) return say("no_answer", "No picture from the phone yet. If it is locked, unlock it.")
        if (stage === 0 && seconds >= 8) return say("no_phone", "No phone yet. Is Bluetooth on, and is the phone in the car?")
        if (stage > 0 && stage < 3 && seconds >= 20) return say("slow", "This takes longer than usual. Is Wi-Fi on in the phone?")
        return ""
    }
    function get(path, done) {
        var xhr = new XMLHttpRequest()
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE) return
            var d = null
            try { d = JSON.parse(xhr.responseText) } catch (e) {}
            done(d)
        }
        try { xhr.open("GET", "http://127.0.0.1:8787" + path, true); xhr.send(null) } catch (e) { done(null) }
    }
    function loadWords() { get("/api/carplay/wait?extra=100", function(d) { if (d && d.texts) words = d.texts }) }
    function tapped(id) {
        tapId = 0; noteDelay.stop()
        if (id !== 8 && id !== 9) return
        if (!bridgeInstalled) return
        closed = false; hold.stop(); seconds = 0; tapId = id
        loadWords()
        tapDelay.restart(); noteDelay.restart()
    }
    // One at a time: with a backend that hangs they would queue up in front of the taps
    property var pollXhr: null
    property int pollAge: 0
    function poll() {
        if (pollXhr) {
            pollAge = pollAge + 1
            if (pollAge < 7) return
            var old = pollXhr
            pollXhr = null
            try { old.abort() } catch (e) {}
        }
        pollAge = 0
        var xhr = new XMLHttpRequest()
        pollXhr = xhr
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE || pollXhr !== xhr) return
            pollXhr = null
            var d = null
            try { d = JSON.parse(xhr.responseText) } catch (e) {}
            if (d && !homeGone) took(d)
        }
        try { xhr.open("GET", "http://127.0.0.1:8787/api/carplay/opening", true); xhr.send(null) } catch (e) { pollXhr = null }
    }
    function close() { closed = true; hold.restart(); tapId = 0; noteDelay.stop(); linger.stop() }
    function closeByDriver() { close(); get("/api/carplay/wait?extra=102", function(d) {}) }
    function took(d) {
        if (d && d.installed === false) {
            bridgeInstalled = false
            phase = 0
            stage = 0
            tapId = 0
            noteDelay.stop()
            linger.stop()
            return
        }
        var p = d && d.opening ? d.opening : 0
        if (p === 3 && phase === 0 && !tapId && !hold.running) { closed = false; seconds = 0 }
        if (p === 3 && phase !== 3 && !tapId && !closed) {
            seconds = 0
            get("/api/carplay/wait?extra=101", function(d) {})
        }
        if (p === 0 && phase > 0 && shown) linger.restart()    // smooth handoff until CarPlay is drawn
        phase = p
        stage = d && d.stage ? d.stage : 0
    }

    // Home is out of sight and the pill was closed. If the car no longer waits for CarPlay, the drop is over (CarPlay
    // is back in front) and the next one counts. After a look into another app it still waits: stays closed.
    function settled(d) { if (homeGone && closed && d && d.opening === 0) { phase = 0; closed = false } }

    onHomeGoneChanged: if (homeGone) { tapId = 0; if (!closed) phase = 0; noteDelay.stop(); linger.stop() }
    onShownChanged: if (shown) loadWords()

    Timer { id: tapDelay; interval: 600 }
    Timer { id: linger; interval: 2500 }
    Timer {
        // closed: what the car still does for the same drop does not open it again; once the
        // window expires while away from Home (e.g. back in CarPlay), arm recovery for future drops
        id: hold; interval: 15000
        onTriggered: if (page.homeGone) { page.phase = 0; page.closed = false }
    }
    Timer {
        interval: 3000; repeat: true; running: page.homeGone && page.closed && page.bridgeInstalled
        onTriggered: page.get("/api/carplay/opening", page.settled)
    }
    Timer {
        // The backend notes the tap and opens the projection as soon as it is ready
        id: noteDelay; interval: 1500
        onTriggered: if (!page.homeGone && page.bridgeInstalled) page.get("/api/carplay/wait?extra=" + page.tapId, function(d) {})
    }
    Timer {
        id: pollTimer
        interval: 700; repeat: true; running: !page.homeGone && page.bridgeInstalled
        onTriggered: page.poll()
    }
    Timer {
        interval: 1000; repeat: true; running: page.shown
        onTriggered: {
            page.seconds = page.seconds + 1
            // The question for the words can get lost while the car is busy: English until the next time without this
            if (page.seconds % 3 === 0 && !page.words.link) page.loadWords()
            if (page.seconds >= page.limit) page.close()   // no decision of the driver: what waits in the backend goes on
        }
    }

    // Compact non-blocking translucent pill anchored near bottom center of Home
    Rectangle {
        id: pill
        objectName: "openingPill"
        visible: page.shown
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.bottom: parent.bottom
        anchors.bottomMargin: 28
        width: Math.min(1080, Math.max(520, parent.width - 160))
        height: Math.max(76, pillCol.height + 26)
        radius: 26
        color: "#E614181F"
        border.width: 1
        border.color: "#4DFFFFFF"

        Row {
            id: pillRow
            anchors.centerIn: parent
            spacing: 18

            // Subtle 3-dot activity pulse
            Row {
                anchors.verticalCenter: parent.verticalCenter
                spacing: 8
                Repeater {
                    model: 3
                    Rectangle {
                        width: 9; height: 9; radius: 5; color: "#FFFFFF"; opacity: 0.28
                        SequentialAnimation on opacity {
                            running: page.shown; loops: Animation.Infinite
                            PauseAnimation { duration: index * 200 }
                            NumberAnimation { to: 1; duration: 300 }
                            NumberAnimation { to: 0.28; duration: 300 }
                            PauseAnimation { duration: 600 - index * 200 }
                        }
                    }
                }
            }

            Column {
                id: pillCol
                anchors.verticalCenter: parent.verticalCenter
                width: pill.width - 180
                spacing: 4

                Text {
                    id: titleText
                    property string appName: page.tapId === 8 && page.phase === 0 ? "Android Auto" : "Apple CarPlay"
                    text: appName + "  \u00B7  " + page.stageLabel()
                    color: "#FFFFFF"
                    font.pixelSize: 24
                    elide: Text.ElideRight
                    width: parent.width
                }

                Text {
                    id: subText
                    property string hint: page.hintLabel()
                    text: hint.length > 0 ? (hint + " (" + page.seconds + " s)") : (page.seconds + " s")
                    color: hint.length > 0 ? "#FFCC00" : "#A0AAB8"
                    font.pixelSize: 19
                    wrapMode: Text.WordWrap
                    width: parent.width
                }
            }

            // Small dismiss / cancel button strictly inside the pill
            Rectangle {
                id: closeBtn
                objectName: "openingCloseBtn"
                anchors.verticalCenter: parent.verticalCenter
                width: 48; height: 48; radius: 24
                color: closeArea.pressed ? "#59FFFFFF" : "#26FFFFFF"
                Text {
                    anchors.centerIn: parent
                    text: "\u00D7"
                    color: "#FFFFFF"
                    font.pixelSize: 28
                }
                MouseArea {
                    id: closeArea
                    anchors.fill: parent
                    onClicked: page.closeByDriver()
                }
            }
        }
    }
}
