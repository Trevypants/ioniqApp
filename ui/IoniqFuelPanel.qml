// IoniqFuelPanel.qml - Live engine dashboard for petrol / diesel / hybrid cars (Gen5W_L).
// Bound non-destructively over the chosen Split-Screen widget QML (Compass or Clock).
// Top: engine speed + 5-min bar graph, or engine temperature + 10-min bar graph (tap the top to
// switch). Bottom: 6 customizable tiles (tap any tile to cycle through 11 live car metrics).
// Reads local file:///tmp/ioniq_panel/line and stores choices with Canvas.save() triggers (NEVER HTTP
// XMLHttpRequest, which would load conflicting libssl inside AppNavi when Navigation hosts the split screen).
import QtQuick 2.0
import "../../../../rw_data/ioniqapp/ui/I18n.js" as I18n
import "../../../../rw_data/ioniqapp/ui/Theme.js" as Theme

Item {
    id: root
    property bool omPanel: true
    property bool omShown: false
    property bool omDay: true
    property bool shown: omShown
    property bool fullSize: (typeof AWModel !== "undefined" && parent && parent.height >= 600) ? (parent.height >= 700)
                          : (typeof CompassWidgetModelAW !== "undefined") ? !!CompassWidgetModelAW.fullSize
                          : (typeof ClockWidgetModelAW !== "undefined") ? !!ClockWidgetModelAW.fullSize
                          : true
    width: 640
    height: (typeof AWModel !== "undefined" && parent && parent.height >= 600) ? parent.height : (fullSize ? 720 : 630)
    property string fontR: (typeof AWModel !== "undefined") ? "AW_FONT_R_NORMAL" : "HKMC_FONT_R"
    property string appLang: "en"
    property bool day: (typeof AWModel !== "undefined" && AWModel.dayNightSuffix !== undefined)
                       ? (AWModel.dayNightSuffix === "#GUI_DAY")
                       : omDay
    // Multi-brand palette: Kia Neon (purple) / Kia Blue (Eco cobalt) stay dark; Hyundai follows day/night
    property string activeBrand: "hyundai"
    property bool isKia: activeBrand === "kia" || activeBrand === "kia_blue"
    property var th: Theme.palette(activeBrand, day)
    property color ink: th.splitInk
    property color soft: th.splitSoft
    property color mark: th.splitMark
    property color into: th.splitInto
    property color plate: th.splitPlate
    property color line: th.splitLine
    property color warn: th.warn

    function tr(text) {
        return I18n.translate(root.appLang, text, Array.prototype.slice.call(arguments, 1))
    }

    property var b: ({})                    // latest telemetry key=value snapshot
    property var hr: []                     // rpm, 60 x 5 s
    property var hc: []                     // coolant degC, 60 x 10 s
    property bool down: false               // ioniq-carinfo service not answering
    property bool noCan: false              // no CAN frame seen yet
    property double held: 0                 // recent tap timestamp so an older line does not revert it
    property int hd: 0
    property var tl: [0, 1, 2, 3, 5, 6]
    property int hit: -1

    function num(v, d) {
        return (v === null || v === undefined || isNaN(v))
               ? "--"
               : (Math.abs(v) < 0.5 * Math.pow(10, -d) ? 0 : v).toFixed(d)
    }

    property int tiles: 11
    // Trip time: minutes under an hour, else h:mm
    function trip(s) {
        if (s === undefined || isNaN(s)) return ["--", "min"]
        var m = Math.floor(s / 60)
        if (m < 60) return ["" + m, "min"]
        var r = m % 60
        return [Math.floor(m / 60) + ":" + (r < 10 ? "0" : "") + r, "h"]
    }
    function service(v) {
        if (v === undefined || isNaN(v)) return [tr("Service"), "--", "km"]
        if (v < 0) return [tr("Overdue"), root.num(-v, 0), "km"]
        return [tr("Service"), root.num(v, 0), "km"]
    }
    // Calm emphasis for a service that is near or overdue
    function dueSoon(v) { return typeof v === "number" && !isNaN(v) && v < 1000 }

    function tile(i) {
        var o = root.b
        switch (i) {
        case 0:  return [tr("Range"), root.num(o.range, 0), "km"]
        case 1:  return [tr("Average use"), root.num(o.avg, 1), "L/100 km"]
        case 2:  return [tr("Engine temp"), root.num(o.clt, 0), "°C"]
        case 3:  return [tr("Outside"), root.num(o.ot, 0), "°C"]
        case 4:  return [tr("12V battery"), root.num(o.v12, 1), "V"]
        case 5:  return root.service(o.svc)
        case 6:  return [tr("Trip distance"), root.num(o.dk, 1), "km"]
        case 7:  return [tr("Trip time")].concat(root.trip(o.dt))
        case 8:  return [tr("Gearbox temp"), root.num(o.atf, 0), "°C"]
        case 9:  return [tr("Speed"), root.num(o.spd, 0), "km/h"]
        default: return [tr("Odometer"), root.num(o.odo, 0), "km"]
        }
    }

    // Engine temperature state: 0 unknown, 1 warming up, 2 warm, 3 hot
    property int heat: (b.clt === undefined || isNaN(b.clt)) ? 0 : b.clt < 70 ? 1 : b.clt > 115 ? 3 : 2

    function readLangOnce() {
        var xhr = new XMLHttpRequest()
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE) return
            var m = /(^|\n)LANG=([a-z]+)/.exec("" + xhr.responseText)    // not DETECTED_LANG=
            if (m && I18n.isSupported(m[2])) root.appLang = m[2]
        }
        try { xhr.open("GET", "file:///rw_data/ioniqapp/settings.conf", true); xhr.send(null) } catch (e) {}
    }

    // Local file:// read (safe inside AppNavi; avoids HTTP libssl conflict)
    function readBrandOnce() {
        var xhr = new XMLHttpRequest()
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE) return
            var b = ("" + xhr.responseText).replace(/\s+/g, "").toLowerCase()
            if (b === "kia" || b === "kia_blue" || b === "genesis" || b === "hyundai") root.activeBrand = b
        }
        try { xhr.open("GET", "file:///rw_data/ioniqapp/brand", true); xhr.send(null) } catch (e) {}
    }

    Component.onCompleted: {
        root.readLangOnce()
        root.readBrandOnce()
        root.read(false)
    }
    onShownChanged: if (root.shown) root.poll()
    Timer { interval: 5000; repeat: true; running: root.shown; onTriggered: root.poll() }
    Timer { id: hitOff; interval: 180; onTriggered: root.hit = -1 }

    function list(s) {
        var w = s.split(","), r = []
        for (var i = 0; i < w.length; i++) r.push(w[i] === "-" ? null : parseFloat(w[i]))
        return r
    }

    Canvas { id: note; width: 2; height: 2; contextType: "2d"; onAvailableChanged: if (root.shown) root.poll() }
    function poll() { note.save("/tmp/ioniq_panel/see.png"); answer.restart() }
    Timer { id: answer; interval: 1700; onTriggered: root.read(true) }
    property int seen: -1
    property int miss: 0
    function read(fromPoll) {
        var xhr = new XMLHttpRequest()
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE) return
            var txt = ("" + xhr.responseText).replace(/\s+$/, "")
            if (!txt) { if (fromPoll) { root.miss = root.miss + 1; root.down = (root.miss >= 2) } return }
            var o = {}, c = {}, w = txt.split(" ")
            for (var i = 0; i < w.length; i++) {
                var p = w[i].split("=")
                if (p.length === 2 && p[1] !== "") { o[p[0]] = parseFloat(p[1]); c[p[0]] = p[1] }
            }
            if (c.lang && I18n.isSupported(c.lang)) root.appLang = c.lang
            if (o.n === undefined) { if (fromPoll) { root.miss = root.miss + 1; root.down = (root.miss >= 2) } return }
            if (o.n === root.seen) {
                if (fromPoll) { root.miss = root.miss + 1; root.down = (root.miss >= 2) }
                return
            }
            root.miss = 0; root.down = false
            root.noCan = (c.err === "no-can")
            root.seen = o.n; root.b = o
            root.hr = c.hr ? root.list(c.hr) : []; root.hc = c.hc ? root.list(c.hc) : []
            if (Date.now() - root.held < 4000) return
            if (!isNaN(o.hd)) root.hd = o.hd % 2
            var l = c.tl ? c.tl.split(".") : []
            if (l.length === 6) {
                for (i = 0; i < 6; i++) l[i] = (parseInt(l[i], 10) || 0) % root.tiles
                root.tl = l
            }
        }
        try { xhr.open("GET", "file:///tmp/ioniq_panel/line", true); xhr.send(null) } catch (e) { root.down = true }
    }

    function keep(k, v) { root.held = Date.now(); note.save("/tmp/ioniq_panel/" + k + "_" + v + ".png") }

    // Forwarded tap from QHMI_RingList / QHMI_RingList4G
    function omTap(x, y) {
        y -= area.y
        if (y >= 336) {
            var i = Math.floor((y - 336) / 94) * 2 + (x >= 312 ? 1 : 0)
            if (i < 0 || i > 5 || x > 595) return
            var l = root.tl.slice(0), n = l[i]
            do n = (n + 1) % root.tiles; while (l.indexOf(n) >= 0)
            l[i] = n; root.tl = l; root.hit = i; hitOff.restart(); root.keep("tl", l.join("."))
        } else {
            root.hd = 1 - root.hd; root.keep("hd", root.hd)
        }
    }

    Item {
        id: area
        width: 640; height: 630; y: root.fullSize ? 45 : 0

        Text {
            x: 40; y: 30; width: 270; elide: Text.ElideRight
            font.family: root.fontR; font.pixelSize: 26; color: root.soft
            text: root.hd === 1 ? tr("Engine temperature") : tr("Engine speed")
        }
        Text {
            id: big; x: 40; y: 58; font.family: root.fontR; font.pixelSize: 82
            color: root.hd === 1 && root.heat === 3 ? root.warn : root.ink
            text: root.hd === 1 ? root.num(root.b.clt, 0) : root.num(root.b.rpm, 0)
        }
        Rectangle {
            visible: root.hd === 1 && root.heat > 0
            x: side.x - 12; y: side.y - 6; width: side.width + 24; height: side.height + 12
            radius: 10; color: root.plate
        }
        Text {
            id: unit
            anchors.left: big.right; anchors.leftMargin: 12
            anchors.baseline: big.baseline
            font.family: root.fontR; font.pixelSize: 28; color: root.soft
            text: root.hd === 1 ? "°C" : "rpm"
        }
        Text {
            id: side
            anchors.right: parent.right; anchors.rightMargin: root.hd === 1 ? 72 : 60
            y: 34; width: Math.min(implicitWidth, 220); elide: Text.ElideRight
            horizontalAlignment: Text.AlignRight
            font.family: root.fontR; font.pixelSize: 24; color: root.hd === 1 && root.heat === 3 ? root.warn : root.soft
            text: root.hd === 1 ? (root.heat === 1 ? tr("warming up") : root.heat === 2 ? tr("warm") : root.heat === 3 ? tr("hot") : "")
                : (root.b.spd === undefined || isNaN(root.b.spd)) ? "" : root.num(root.b.spd, 0) + " km/h"
        }

        // Single Canvas bar chart: rpm (auto scale, at least 0..3000) or coolant (fixed 0..120 degC)
        Canvas {
            id: graph
            x: 40; y: 168; width: 540; height: 126
            property var v: root.hd === 1 ? root.hc : root.hr
            property bool day: root.day
            property color mk: root.mark
            onVChanged: requestPaint()
            onDayChanged: requestPaint()
            onMkChanged: requestPaint()
            onPaint: {
                var g = getContext("2d"), n = 60, i, w = width / n, top = 120
                if (!g) return
                g.clearRect(0, 0, width, height)
                if (root.hd !== 1) {
                    top = 3000
                    for (i = 0; v && i < v.length; i++) top = Math.max(top, Math.ceil((v[i] || 0) / 1000) * 1000)
                }
                var k = (height - 2) / top
                for (i = 0; v && i < v.length; i++) {
                    if (v[i] === null || v[i] === undefined || isNaN(v[i])) continue
                    var h = Math.max(2, Math.min(v[i], top) * k)
                    g.fillStyle = root.hd !== 1 ? root.mark : v[i] > 115 ? root.warn : v[i] < 70 ? root.into : root.mark
                    g.fillRect(Math.round((i + n - v.length) * w), height - 1 - h, Math.round(w) - 2, h)
                }
                if (root.hd === 1) {                 // 70 degC: the engine is warm above it
                    g.fillStyle = root.ink; g.globalAlpha = 0.35
                    g.fillRect(0, Math.round(height - 1 - 70 * k), width, 1)
                    g.globalAlpha = 1
                }
                g.fillStyle = root.line; g.fillRect(0, height - 1, width, 1)
            }
        }

        Text {
            x: 40; y: 300; width: 340; elide: Text.ElideRight
            font.family: root.fontR; font.pixelSize: 20; color: root.soft
            text: root.down ? tr("Telemetry service offline")
                : root.noCan ? tr("Waiting for CAN data")
                : root.hd === 1 ? tr("Last 10 minutes") : tr("Last 5 minutes")
        }
        Text {
            anchors.right: graph.right; y: 300; width: 190; elide: Text.ElideLeft
            horizontalAlignment: Text.AlignRight
            font.family: root.fontR; font.pixelSize: 20; color: root.soft
            text: {
                var u = 0
                for (var i = 0; i < graph.v.length; i++) u = Math.max(u, graph.v[i] || 0)
                return u > 0 ? tr("peak %1", root.num(u, 0) + (root.hd === 1 ? " °C" : " rpm")) : ""
            }
        }

        Repeater {
            model: 6
            Rectangle {
                property var t: root.tile(root.tl[index])
                property bool due: root.tl[index] === 5 && root.dueSoon(root.b.svc)
                x: index % 2 ? 315 : 40; y: 338 + Math.floor(index / 2) * 94
                width: 265; height: 86; radius: 12
                color: root.hit === index ? root.line : root.plate
                border.width: due ? 2 : 0; border.color: root.warn
                Text {
                    x: 16; y: 8; width: 240
                    wrapMode: Text.NoWrap; elide: Text.ElideRight
                    font.family: root.fontR; font.pixelSize: 22; color: parent.due ? root.warn : root.soft; text: parent.t[0]
                }
                Text {
                    id: val; x: 16; y: 34
                    font.family: root.fontR; font.pixelSize: 38; color: parent.due ? root.warn : root.ink; text: parent.t[1]
                }
                Text {
                    anchors.left: val.right; anchors.leftMargin: 8; anchors.baseline: val.baseline
                    font.family: root.fontR; font.pixelSize: 22; color: root.soft; text: parent.t[2]
                }
            }
        }
    }
}
