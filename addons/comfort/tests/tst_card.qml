import QtQuick 2.4
import QtTest 1.0

// The card with our row, run by tests/car.py together with the real program and a stand-in for the car.
Item {
    id: screen
    width: 640
    height: 720

    Loader { id: card }
    Canvas { id: pen; width: 2; height: 2; contextType: "2d" }

    TestCase {
        name: "Card"
        when: windowShown

        function happens(what) { pen.save("/tmp/car/" + what + ".png"); }

        function find(name, item) {
            if (item.objectName === name)
                return item;
            for (var i = 0; i < item.children.length; i++) {
                var found = find(name, item.children[i]);
                if (found)
                    return found;
            }
            return null;
        }
        function part(name) { return find(name, card.item); }
        function says(name) { return find("says", part(name)).text; }
        function shown(name) { return part(name) !== null && part(name).visible; }
        function becomes(name, text) { tryVerify(function() { return says(name) === text; }, 6000, name + " " + text); }
        // What the car itself does, in its own numbers: both seats and the wheel
        property string now: ""
        function does(what) {
            tryVerify(function() {
                var file = new XMLHttpRequest();
                file.onreadystatechange = function() { if (file.readyState === XMLHttpRequest.DONE) now = file.responseText; };
                file.open("GET", "file:///tmp/car/now");
                file.send();
                return now === what;
            }, 6000, "the car does " + what);
        }
        // As the car gives a tap to the card: from its upper left corner
        function tap(x) { card.item.omTap(x, 45 + 570); }
        function places(name) {
            var found = 0, all = part(name).children;
            for (var i = 0; i < all.length; i++)
                if (all[i].place !== undefined && all[i].visible)
                    found++;
            return found;
        }

        function initTestCase() {
            card.source = "/a/b/c/d/Card.qml";
            compare(card.status, Loader.Ready);
            card.item.omShown = true;
            tryVerify(function() { return pen.available; });
        }

        function test_1_the_tiles_stay_until_the_car_has_spoken() {
            wait(1500);
            verify(!shown("driver") && !shown("passenger") && !shown("wheel"));
            var before = "" + card.item.tl;
            tap(100);
            verify("" + card.item.tl !== before);
            happens("speaks-on");
            tryVerify(function() { return shown("driver") && shown("passenger") && shown("wheel"); });
            compare([says("driver"), says("passenger"), part("wheel").on], ["Off", "Off", false]);
        }

        function test_2_taps_warm_and_cool() {
            var tiles = "" + card.item.tl;
            tap(200);
            becomes("driver", "Heat 1");
            tap(200);
            tap(200);
            tap(200);
            becomes("driver", "Heat 3");
            tap(400);
            becomes("passenger", "Cool 1");
            tap(310);
            tryVerify(function() { return part("wheel").on; });
            does("8 3 1");
            wait(3500);
            compare([says("driver"), says("passenger"), part("wheel").on], ["Heat 3", "Cool 1", true]);
            for (var i = 0; i < 4; i++)
                tap(60);
            becomes("driver", "Cool 1");
            tap(310);
            tryVerify(function() { return !part("wheel").on; });
            // Between the parts there is nothing, also not one of the tiles
            tap(257);
            card.item.omTap(200, 45 + 620);
            compare("" + card.item.tl, tiles);
            does("3 3 0");
        }

        function test_3_the_other_tiles_still_change() {
            var before = "" + card.item.tl;
            card.item.omTap(100, 45 + 350);
            verify("" + card.item.tl !== before);
        }

        function test_4_shows_what_the_car_does_by_itself() {
            happens("seat-driver-" + (6 | 7 << 3));
            becomes("driver", "Heat 2");
        }

        function test_5_a_seat_that_does_not_follow_goes_back() {
            happens("obeys-off");
            tap(200);
            becomes("driver", "Heat 3");
            becomes("driver", "Heat 2");
            happens("obeys-on");
        }

        function test_6_shows_only_what_a_seat_has() {
            compare(places("driver"), 7);
            happens("seat-passenger-" + (2 | 2 << 3));
            tryVerify(function() { return places("passenger") === 4; });
            happens("seat-passenger-" + (5 | 2 << 3));
            tryVerify(function() { return places("passenger") === 5; });
            happens("seat-passenger-" + (2 << 3));
            tryVerify(function() { return !shown("passenger"); });
            tap(500);
            verify(shown("driver"));
            happens("seat-passenger-" + (6 | 2 << 3));
            tryVerify(function() { return shown("passenger"); });
        }

        function test_7_by_day_and_in_another_language() {
            card.item.appLang = "de";
            becomes("passenger", "Aus");
            compare(says("driver"), "Warm 2");
            card.item.omDay = false;
            verify(shown("driver"));
            card.item.omDay = true;
            card.item.appLang = "en";
        }

        function test_8_without_the_program_the_tiles_come_back() {
            var row = part("driver").parent;
            row.folder = "/tmp/nothing";
            tryVerify(function() { return !shown("driver") && !shown("wheel"); }, 6000);
            row.folder = "/tmp/ioniq_comfort";
            tryVerify(function() { return shown("driver"); });
        }
    }
}
