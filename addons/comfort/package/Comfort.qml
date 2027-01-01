// The seats and the steering wheel, as the bottom row of the card beside Android Auto. IoniqSplitPanel.qml loads it
// and gives it the taps. It shows what the program "comfort" writes, and writes the taps down for it: a web request
// from here would crash the car's navigation.
import QtQuick 2.0

Item {
    id: row

    property var card: null
    property string folder: "/tmp/ioniq_comfort"
    property var seats: ({})
    property var wheel: null
    property string alive: ""
    property double heard: 0
    property bool showing: false
    property string touched: ""
    property double number: 0
    property color warm: "#F08A3C"
    property color cool: card && card.day ? "#1C86BE" : "#45B4E8"

    // Heating and cooling. The card has its other words in these languages, but not these two
    property var words: ({
        "da": ["Varme", "Køl"], "de": ["Warm", "Kühl"], "es": ["Calor", "Frío"], "fr": ["Chaud", "Froid"],
        "it": ["Caldo", "Freddo"], "pl": ["Ciepło", "Chłód"], "sk": ["Teplo", "Chlad"], "sv": ["Värme", "Kyla"],
        "tr": ["Sıcak", "Soğuk"]
    })
    function word(which) { return (words[card.appLang] || ["Heat", "Cool"])[which]; }

    // One tap. True when it was for this row
    function tap(x, y) {
        if (y < 524)
            return false;
        // There is some empty card below the row
        if (y > 612)
            return true;
        var what = "";
        if (x >= 40 && x < 252)
            what = seats.driver ? "driver" + side(x - 40) : "";
        else if (x >= 262 && x < 358)
            what = wheel === null ? "" : "wheel";
        else if (x >= 368 && x < 580)
            what = seats.passenger ? "passenger" + side(x - 368) : "";
        if (what !== "") {
            // Each tap has a higher number than the one before, also within a millisecond
            number = Math.max(number + 1, Date.now());
            pen.save(folder + "/" + number + "-" + what + ".png");
            touched = what;
            untouched.restart();
        }
        return true;
    }

    function side(x) { return x < 106 ? "-cooler" : "-warmer"; }

    function take(line) {
        var parts = line.replace(/\s+$/, "").split(" "), found = {}, on = null;
        // The same number again: the program has not written since
        if (parts[0] !== alive) {
            alive = parts[0];
            heard = Date.now();
        }
        for (var i = 1; i < parts.length; i++) {
            var word = parts[i].split("="), numbers = word[1].split("/");
            if (word[0] === "wheel")
                on = word[1] === "1";
            else
                found[word[0]] = {"level": +numbers[0], "heat": +numbers[1], "cool": +numbers[2]};
        }
        seats = found;
        wheel = on;
        showing = parts.length > 1 && Date.now() - heard < 4000;
    }

    function look() {
        var file = new XMLHttpRequest();
        file.onreadystatechange = function() {
            if (file.readyState === XMLHttpRequest.DONE && row)
                row.take("" + file.responseText);
        };
        file.open("GET", "file://" + folder + "/line");
        file.send();
    }

    Timer { interval: 300; repeat: true; triggeredOnStart: true; running: row.card !== null && row.card.shown; onTriggered: row.look() }
    Timer { id: untouched; interval: 180; onTriggered: row.touched = "" }
    Canvas { id: pen; width: 2; height: 2; contextType: "2d" }

    Repeater {
        model: row.card ? ["driver", "passenger"] : []
        Rectangle {
            id: box
            objectName: modelData
            property var seat: row.seats[modelData] || null
            property int level: seat ? seat.level : 0
            property color tint: level > 0 ? row.warm : level < 0 ? row.cool : row.card.soft
            visible: row.showing && seat !== null
            x: index ? 368 : 40; y: 526
            width: 212; height: 86; radius: 12
            color: row.touched.indexOf(modelData) === 0 ? row.card.line : row.card.plate
            border.width: level ? 2 : 0
            border.color: tint

            Text {
                x: 14; y: 8; width: 184 - says.width - 8
                wrapMode: Text.NoWrap; elide: Text.ElideRight
                fontSizeMode: Text.HorizontalFit; minimumPixelSize: 15; height: 28; verticalAlignment: Text.AlignVCenter
                font.family: row.card.fontR; font.pixelSize: 21; color: row.card.soft
                text: index ? row.card.tr("Passenger") : row.card.tr("Driver")
            }
            Text {
                id: says
                objectName: "says"
                anchors.right: parent.right; anchors.rightMargin: 14; y: 8
                font.family: row.card.fontR; font.pixelSize: 21; color: box.tint
                text: box.level > 0 ? row.word(0) + " " + box.level
                    : box.level < 0 ? row.word(1) + " " + -box.level : row.card.tr("Off")
            }
            // Three places to each side of the middle. A place that the seat does not have stays empty
            Repeater {
                model: 7
                Rectangle {
                    property int place: index - 3
                    property bool lit: place > 0 ? box.level >= place : place < 0 && box.level <= place
                    visible: box.seat !== null && place <= box.seat.heat && -place <= box.seat.cool
                    x: 14 + index * 29 - (place > 0 ? 15 : 0); y: 48
                    width: place ? 25 : 10; height: 20; radius: 4
                    color: lit ? box.tint : place || !box.level ? (place ? row.card.line : row.card.ink) : row.card.soft
                }
            }
        }
    }

    Rectangle {
        objectName: "wheel"
        property bool on: row.wheel === true
        visible: row.showing && row.wheel !== null
        x: 262; y: 526; width: 96; height: 86; radius: 12
        color: !row.card ? "transparent" : row.touched === "wheel" ? row.card.line : row.card.plate
        border.width: on ? 2 : 0
        border.color: row.warm

        Canvas {
            id: picture
            property color pencil: parent.on ? row.warm : row.card ? row.card.soft : row.warm
            anchors.centerIn: parent
            width: 56; height: 56
            onPencilChanged: requestPaint()
            onPaint: {
                var c = getContext("2d");
                c.reset();
                c.strokeStyle = pencil;
                c.lineWidth = 5;
                c.beginPath(); c.arc(28, 28, 24, 0, 2 * Math.PI); c.stroke();
                c.beginPath(); c.arc(28, 28, 6, 0, 2 * Math.PI); c.stroke();
                c.beginPath();
                c.moveTo(4, 26); c.lineTo(22, 28);
                c.moveTo(52, 26); c.lineTo(34, 28);
                c.moveTo(28, 34); c.lineTo(28, 52);
                c.stroke();
            }
        }
    }
}
