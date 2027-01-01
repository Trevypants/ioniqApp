import QtQuick 2.4

// The page of the add-on "Updates". It runs inside Hyundai's Home screen with Qt 5.4, which reads only ES5.
// Everything it shows comes from the program behind it, which is asked every few seconds.
Rectangle {
    id: page
    objectName: "page"
    width: 1920
    height: 720
    color: isDay ? "#F2F4F7" : "#0B0E13"

    signal closeRequested()

    property string api: "http://127.0.0.1:8791"
    property bool isDay: typeof AppHomeModel !== "undefined" && AppHomeModel.dayLightSuffix === "#GUI_DAY"
    property color ink: isDay ? "#15191F" : "#F2F5FA"
    property color faint: isDay ? "#5A6472" : "#94A0B2"
    property color card: isDay ? "#FFFFFF" : "#151A22"
    property color accent: isDay ? "#0073B7" : "#3DA5E0"
    property color bad: isDay ? "#B3261E" : "#FF8A80"

    // What the program said last. Without an answer there is nothing to show
    property var facts: null
    property bool reached: true
    property var request: null
    property var life: ({"gone": false})
    property string order: ""
    property int waited: 0
    property string doing: facts ? facts.doing : "idle"
    // The installer stops the program behind this page. That it does not answer then is as it should be
    property bool lost: !reached && doing !== "installing"
    property bool usable: reached && facts !== null && doing === "idle" && order === ""

    function ask(method, path) {
        var xhr = new XMLHttpRequest();
        // An answer can come after the page was closed. Then only this is still there
        var life = page.life;
        request = xhr;
        waited = 0;
        xhr.onreadystatechange = function() {
            // An answer that comes after we gave up on it is none
            if (life.gone || xhr.readyState !== XMLHttpRequest.DONE || page.request !== xhr)
                return;
            page.finish(xhr.status === 200 ? xhr.responseText : "");
        };
        xhr.open(method, api + path);
        xhr.send();
    }

    function finish(text) {
        request = null;
        var answer = null;
        try {
            answer = JSON.parse(text);
        } catch (error) {
            answer = null;
        }
        reached = answer !== null;
        if (reached)
            facts = answer;
        next();
    }

    // One question at a time. A tap waits for the answer to the question before it
    function next() {
        if (order === "")
            return;
        var path = order;
        order = "";
        ask("POST", path);
    }

    function tap(path) {
        order = path;
        if (request === null)
            next();
    }

    function lookedAt(seconds) {
        if (!seconds)
            return "Not looked for a new version yet";
        return "Last looked on " + Qt.formatDateTime(new Date(seconds * 1000), "d MMMM, hh:mm");
    }

    Component.onCompleted: ask("GET", "/state")
    Component.onDestruction: life.gone = true

    Timer {
        interval: 1000
        repeat: true
        running: true
        onTriggered: {
            page.waited += 1;
            if (page.request !== null) {
                // The car can take seconds to answer, more than that is a program that does not run
                if (page.waited > 15) {
                    var given = page.request;
                    page.request = null;
                    given.abort();
                    page.finish("");
                }
            } else if (page.waited >= (page.doing === "idle" ? 3 : 1)) {
                page.ask("GET", "/state");
            }
        }
    }

    // ---- Parts ----

    Component {
        id: buttonLook
        Rectangle {
            property var owner: parent
            radius: 12
            color: !owner.enabled ? "transparent" : owner.main ? page.accent : page.card
            border.width: owner.main && owner.enabled ? 0 : 2
            border.color: owner.enabled ? page.accent : page.faint
            opacity: owner.enabled ? 1 : 0.5
            Text {
                anchors.centerIn: parent
                text: parent.owner.label
                textFormat: Text.PlainText
                font.family: "HKMC_FONT_B"
                font.pixelSize: 30
                color: !parent.owner.enabled ? page.faint : parent.owner.main ? "#FFFFFF" : page.ink
            }
        }
    }

    // ---- Title ----

    Item {
        id: title
        width: parent.width
        height: 90

        MouseArea {
            objectName: "close"
            width: 140
            height: parent.height
            onClicked: page.closeRequested()
            Text {
                anchors.centerIn: parent
                text: "\u2039"
                font.pixelSize: 72
                color: page.ink
            }
        }
        Text {
            x: 150
            anchors.verticalCenter: parent.verticalCenter
            text: "Updates"
            font.family: "HKMC_FONT_B"
            font.pixelSize: 38
            color: page.ink
        }
        Rectangle {
            anchors.bottom: parent.bottom
            width: parent.width
            height: 2
            color: page.faint
            opacity: 0.3
        }
    }

    // ---- Left: what is in the car ----

    Column {
        x: 60
        y: 130
        width: 760
        spacing: 24

        Text {
            objectName: "version"
            width: parent.width
            text: !page.facts ? "" : page.facts.version ? "Version " + page.facts.version : "A test version"
            textFormat: Text.PlainText
            font.family: "HKMC_FONT_B"
            font.pixelSize: 54
            color: page.ink
        }
        Text {
            objectName: "looked"
            width: parent.width
            text: page.facts ? page.lookedAt(page.facts.looked) : ""
            font.family: "HKMC_FONT_R"
            font.pixelSize: 28
            color: page.faint
        }
        Loader {
            objectName: "look"
            width: 400
            height: 88
            property bool main: page.facts !== null && page.facts.ready === null
            property bool stops: page.doing === "looking"
            property string label: stops ? "Stop" : "Look now"
            enabled: page.usable || stops
            sourceComponent: buttonLook
            MouseArea {
                anchors.fill: parent
                z: 1
                onClicked: page.tap(parent.stops ? "/stop" : "/look")
            }
        }
        Item {
            width: parent.width
            height: 88
            Text {
                anchors.verticalCenter: parent.verticalCenter
                width: 600
                text: "Look by itself after a drive"
                font.family: "HKMC_FONT_R"
                font.pixelSize: 30
                color: page.ink
            }
            Rectangle {
                objectName: "auto"
                property bool on: page.facts !== null && page.facts.auto
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                width: 110
                height: 60
                radius: 30
                color: on ? page.accent : page.faint
                Rectangle {
                    x: parent.on ? 54 : 4
                    y: 4
                    width: 52
                    height: 52
                    radius: 26
                    color: "#FFFFFF"
                }
                MouseArea {
                    anchors.fill: parent
                    anchors.margins: -14
                    enabled: page.reached && page.facts !== null
                    onClicked: page.tap("/auto?on=" + (parent.on ? "0" : "1"))
                }
            }
        }
        Loader {
            objectName: "back"
            width: 400
            height: 72
            visible: page.facts !== null && page.facts.before !== null
            property bool main: false
            property string label: page.facts && page.facts.before ? "Back to version " + page.facts.before : ""
            enabled: page.usable && page.facts.can_install
            sourceComponent: buttonLook
            MouseArea {
                anchors.fill: parent
                z: 1
                onClicked: page.tap("/back")
            }
        }
    }

    // ---- Right: what goes on, and what is new ----

    Rectangle {
        x: 880
        y: 130
        width: 980
        height: 550
        radius: 16
        color: page.card

        Text {
            id: note
            objectName: "note"
            x: 40
            y: 32
            width: parent.width - 80
            wrapMode: Text.WordWrap
            textFormat: Text.PlainText
            font.family: "HKMC_FONT_B"
            font.pixelSize: 30
            color: page.lost || (page.facts && page.doing === "idle" && !page.facts.good) ? page.bad : page.ink
            text: {
                if (page.lost)
                    return "The program behind this page does not answer. If this stays, install again from a USB stick.";
                if (!page.facts)
                    return "";
                if (page.doing === "looking")
                    return "Looking for a new version. Wireless CarPlay and Android Auto pause meanwhile.";
                if (page.doing === "installing")
                    return "Installing. This takes 2 to 4 minutes, then the screen restarts. Do not switch the car off.";
                return page.facts.note;
            }
        }

        Item {
            id: news
            objectName: "news"
            visible: page.reached && page.facts !== null && page.facts.ready !== null && page.doing === "idle"
            anchors.top: note.bottom
            anchors.topMargin: note.text === "" ? 0 : 20
            anchors.bottom: parent.bottom
            anchors.bottomMargin: 32
            x: 40
            width: parent.width - 80
            property var ready: page.facts && page.facts.ready ? page.facts.ready : ({"version": "", "notes": "", "tried": true})

            Text {
                id: newVersion
                objectName: "newVersion"
                width: parent.width
                text: "New: version " + news.ready.version
                textFormat: Text.PlainText
                font.family: "HKMC_FONT_B"
                font.pixelSize: 36
                color: page.ink
            }
            Text {
                id: tried
                objectName: "tried"
                anchors.top: newVersion.bottom
                anchors.topMargin: 6
                width: parent.width
                text: news.ready.tried ? "Tried in the car" : "Not yet tried in the car"
                font.family: "HKMC_FONT_R"
                font.pixelSize: 24
                color: page.faint
            }
            Flickable {
                anchors.top: tried.bottom
                anchors.topMargin: 14
                anchors.bottom: install.top
                anchors.bottomMargin: 14
                width: parent.width
                clip: true
                contentHeight: notes.height
                Text {
                    id: notes
                    objectName: "notes"
                    width: parent.width
                    wrapMode: Text.Wrap
                    textFormat: Text.PlainText
                    text: news.ready.notes
                    font.family: "HKMC_FONT_R"
                    font.pixelSize: 26
                    lineHeight: 1.2
                    color: page.ink
                }
            }
            Loader {
                id: install
                objectName: "install"
                anchors.bottom: parent.bottom
                width: 300
                height: 88
                property bool main: true
                property string label: "Install"
                enabled: page.usable && page.facts.can_install
                sourceComponent: buttonLook
                MouseArea {
                    anchors.fill: parent
                    z: 1
                    onClicked: page.tap("/install")
                }
            }
            Text {
                objectName: "whyNot"
                anchors.left: install.right
                anchors.leftMargin: 30
                anchors.right: parent.right
                anchors.verticalCenter: install.verticalCenter
                wrapMode: Text.WordWrap
                text: page.facts && page.facts.why_not ? page.facts.why_not : "Takes 2 to 4 minutes, then the screen restarts."
                font.family: "HKMC_FONT_R"
                font.pixelSize: 24
                color: page.faint
            }
        }
    }
}
