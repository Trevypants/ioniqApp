import QtQuick 2.4
import QtTest 1.0

// Runs the page for real against tests/stand_in.py.
Item {
    id: screen
    width: 1920
    height: 720

    property string api: "http://127.0.0.1:8799"
    property var page: null
    property var asked: null

    // The page finds the time of day here, as in Hyundai's Home screen
    QtObject {
        id: homeModel
        property string dayLightSuffix: "#GUI_NIGHT"
    }
    property alias model: homeModel

    SignalSpy {
        id: closed
        signalName: "closeRequested"
    }

    TestCase {
        name: "Updates"
        when: windowShown

        function facts(changes) {
            var all = {
                "version": "1.2.0", "looked": 1800000000, "auto": true, "doing": "idle", "note": "", "good": true,
                "ready": null, "before": null, "can_install": true, "why_not": ""
            };
            for (var name in changes)
                all[name] = changes[name];
            return all;
        }

        function send(method, path, body, done) {
            var xhr = new XMLHttpRequest();
            xhr.onreadystatechange = function() {
                if (xhr.readyState === XMLHttpRequest.DONE)
                    done(xhr.status === 200 ? JSON.parse(xhr.responseText) : null);
            };
            xhr.open(method, screen.api + path);
            xhr.send(body);
        }

        function stand(state, delay, broken) {
            var ready = {"done": false};
            send("POST", "/test/state", JSON.stringify({
                "state": state, "delay": delay || 0, "broken": broken || false
            }), function() { ready.done = true; });
            tryVerify(function() { return ready.done; });
        }

        function whatWasAsked() {
            screen.asked = null;
            send("GET", "/test/asked", "", function(answer) { screen.asked = answer; });
            tryVerify(function() { return screen.asked !== null; });
            return screen.asked;
        }

        function orders() {
            return whatWasAsked().asked.filter(function(one) { return one.indexOf("POST") === 0; });
        }

        function open(state, delay, broken) {
            stand(state, delay, broken);
            var made = Qt.createComponent("../package/Updates.qml");
            compare(made.errorString(), "");
            screen.page = made.createObject(screen, {"api": screen.api});
            closed.target = screen.page;
            closed.clear();
            if (!delay)
                tryVerify(function() { return screen.page.request === null; });
        }

        function part(name) {
            var found = findChild(screen.page, name);
            verify(found, name);
            return found;
        }

        function tap(name) {
            mouseClick(part(name));
        }

        function cleanup() {
            closed.target = null;
            if (screen.page)
                screen.page.destroy();
            screen.page = null;
            wait(0);
        }

        function test_shows_what_is_in_the_car() {
            open(facts({}));
            compare(part("version").text, "Version 1.2.0");
            compare(part("looked").text.indexOf("Last looked on "), 0);
            compare(part("note").text, "");
            verify(!part("news").visible);
            verify(!part("back").visible);
            verify(part("auto").on);
            compare(part("look").label, "Look now");
        }

        function test_before_the_first_look() {
            open(facts({"looked": null, "version": null, "auto": false}));
            compare(part("version").text, "A test version");
            compare(part("looked").text, "Not looked for a new version yet");
            verify(!part("auto").on);
        }

        function test_a_tap_looks_and_another_stops() {
            open(facts({}));
            stand(facts({"doing": "looking"}));
            tap("look");
            tryCompare(part("look"), "label", "Stop");
            verify(part("note").text.indexOf("Android Auto pause") > 0);
            tap("look");
            tryVerify(function() { return screen.page.order === "" && screen.page.request === null; });
            compare(orders(), ["POST /look", "POST /stop"]);
        }

        function test_shows_what_is_new_as_plain_text() {
            open(facts({"ready": {"version": "1.3.0", "notes": "<b>One</b>\nTwo", "tried": false}}));
            verify(part("news").visible);
            compare(part("newVersion").text, "New: version 1.3.0");
            compare(part("tried").text, "Not yet tried in the car");
            compare(part("notes").text, "<b>One</b>\nTwo");
            compare(part("notes").textFormat, Text.PlainText);
            compare(part("notes").lineCount, 2);
            verify(part("install").enabled);
            tap("install");
            tryVerify(function() { return orders().length === 1; });
            compare(orders(), ["POST /install"]);
        }

        function test_a_version_that_was_tried() {
            open(facts({"ready": {"version": "1.3.0", "notes": "One", "tried": true}}));
            compare(part("tried").text, "Tried in the car");
        }

        function test_nothing_is_installed_unless_the_car_is_parked() {
            open(facts({
                "ready": {"version": "1.3.0", "notes": "One", "tried": true}, "before": "1.1.0",
                "can_install": false, "why_not": "Put the car in P to install."
            }));
            verify(!part("install").enabled);
            verify(!part("back").enabled);
            compare(part("whyNot").text, "Put the car in P to install.");
            tap("install");
            tap("back");
            wait(100);
            compare(orders(), []);
        }

        function test_while_installing_nothing_else_can_be_tapped() {
            open(facts({
                "doing": "installing", "can_install": false, "before": "1.1.0",
                "ready": {"version": "1.3.0", "notes": "One", "tried": true}
            }));
            verify(part("note").text.indexOf("Do not switch the car off") > 0);
            verify(!part("news").visible);
            verify(!part("look").enabled);
            tap("look");
            tap("back");
            wait(100);
            compare(orders(), []);
        }

        function test_the_installer_stops_the_program_behind_the_page() {
            open(facts({"doing": "installing", "can_install": false}));
            stand(facts({}), 0, true);
            tryCompare(screen.page, "reached", false, 4000);
            verify(part("note").text.indexOf("Do not switch the car off") > 0);
            compare(part("note").color, screen.page.ink);
            verify(!part("look").enabled);
        }

        function test_goes_back() {
            open(facts({"before": "1.1.0", "note": "Version 1.2.0 is installed."}));
            compare(part("note").text, "Version 1.2.0 is installed.");
            compare(part("note").color, screen.page.ink);
            compare(part("back").label, "Back to version 1.1.0");
            tap("back");
            tryVerify(function() { return orders().length === 1; });
            compare(orders(), ["POST /back"]);
        }

        function test_a_trouble_looks_like_one() {
            open(facts({"note": "GitHub asks to wait.", "good": false}));
            compare(part("note").text, "GitHub asks to wait.");
            compare(part("note").color, screen.page.bad);
        }

        function test_switches_looking_by_itself() {
            open(facts({}));
            stand(facts({"auto": false}));
            tap("auto");
            tryCompare(part("auto"), "on", false);
            stand(facts({}));
            tap("auto");
            tryCompare(part("auto"), "on", true);
            compare(orders(), ["POST /auto?on=1"]);
        }

        function test_no_answer_is_told_and_passes() {
            open(facts({}), 0, true);
            verify(part("note").text.indexOf("does not answer") > 0);
            compare(part("note").color, screen.page.bad);
            verify(!part("look").enabled);
            stand(facts({}));
            tryCompare(part("look"), "enabled", true, 6000);
            compare(part("note").text, "");
        }

        function test_an_answer_that_never_comes() {
            open(facts({}), 30);
            screen.page.waited = 15;
            tryCompare(screen.page, "reached", false, 3000);
        }

        function test_asks_one_thing_at_a_time() {
            open(facts({}));
            stand(facts({"doing": "looking"}), 0.4);
            tap("look");
            tap("auto");
            wait(3000);
            var all = whatWasAsked();
            compare(all.most, 1);
            compare(all.asked.slice(0, 2), ["POST /look", "POST /auto?on=0"]);
            verify(all.asked.length > 2, "it goes on asking");
        }

        function test_closing_while_a_question_is_open() {
            open(facts({}), 0.5);
            tap("close");
            compare(closed.count, 1);
            closed.target = null;
            screen.page.destroy();
            screen.page = null;
            wait(800);
        }

        function test_day_and_night() {
            open(facts({}));
            screen.page.isDay = false;
            var night = String(screen.page.color);
            verify(part("version").color.r > 0.8);
            screen.page.isDay = true;
            verify(String(screen.page.color) !== night);
            verify(part("version").color.r < 0.2);
        }
    }
}
