#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# CI does not have firmware. Exercise the exact awk invocation with the host
# or BusyBox shell, including both forms of the editor label.
if [ "$#" -eq 0 ]; then
    node tests/home-layout.cjs
    program=$(cat ui/HomeTiles.awk)
    for copies in 1 2; do
        label='TranslationsModel.getDefineLocalize(label)'
        {
            echo "$label"
            if [ "$copies" = 2 ]; then echo "$label"; fi
        } > "$tmp/labels"
        TILE_FILE=QMenuItemAllowEmptyComp.qml \
            awk "$program" "$tmp/labels" > "$tmp/result"
        [ "$(grep -c 'localIcon' "$tmp/result")" -eq "$copies" ]
    done
    # Exercise the actual delegate binding against both lighting modes.
    echo 'property var iconSource: []' > "$tmp/icon"
    TILE_FILE=QMenuItemAllowEmpty.qml awk "$program" "$tmp/icon" > "$tmp/delegate"
    # Verify AllMenuPage{1,2,3}Display dataChanged + HomeTiles.qml refresh sync for Phone Projection -> Apple CarPlay (#59)
    grep -q 'onDataChanged: if (customTiles) customTiles.refresh(AppHomeModel)' ui/HomeTiles.awk
    grep -q 'page.setProperty(idx, "iconN", iN)' ui/HomeTiles.qml
    grep -q 'page.setProperty(idx, "label", lbl)' ui/HomeTiles.qml
    node - "$tmp/delegate" <<'JS'
const assert = require('node:assert/strict')
const source = require('node:fs').readFileSync(process.argv[2], 'utf8')
const expression = source.match(/property string tileIcon: (.*)/)[1]
const model = {localIcon: 'day.png', nightIcon: 'night.png', AppHomeModel: {}}
const icon = () => require('node:vm').runInNewContext(expression, model)
model.AppHomeModel.dayLightSuffix = '#GUI_DAY'
assert.equal(icon(), 'day.png')
model.AppHomeModel.dayLightSuffix = '#GUI_NIGHT'
assert.equal(icon(), 'night.png')
model.nightIcon = ''
assert.equal(icon(), 'day.png')
delete model.localIcon
assert.equal(icon(), '')
JS
    # Verify ecoType 0 -> 1 transition while prepareAdvancedDisplayList synchronously emits dataChanged:
    # must NEVER recurse infinitely and must cleanly reload layout-85-5-1-12.json!
    node - <<'JS'
const assert = require('node:assert/strict')
const fs = require('node:fs')
const vm = require('node:vm')

const qml = fs.readFileSync('ui/HomeTiles.qml', 'utf8')
const awk = fs.readFileSync('ui/HomeTiles.awk', 'utf8')
assert.ok(awk.includes('customTiles = null\\n        AppHomeModel.prepareAdvancedDisplayList(nbrItemsPerPage);'),
    'HomeTiles.awk must clear customTiles before prepareAdvancedDisplayList')
assert.ok(qml.includes('property bool notifying: false'), 'HomeTiles.qml missing notifying guard')

// Extract profilePath, notifyLoaded, load, rebuild, refresh from HomeTiles.qml and simulate real lifecycle
const fns = {}
for (const name of ['profilePath', 'notifyLoaded', 'load', 'rebuild', 'refresh']) {
    const m = qml.match(new RegExp('function ' + name + '\\([^)]*\\) \\{[\\s\\S]*?\\n    \\}'))
    assert.ok(m, 'missing function ' + name + ' in HomeTiles.qml')
    fns[name] = m[0]
}

const orders = {
    'file:///rw_data/eco-home-tiles/layout-85-5-0-12.json': [],
    'file:///rw_data/eco-home-tiles/layout-85-5-1-12.json': [99001, 1, 2],
}
const pendingXhr = []
const Layout = {
    cache: {},
    readOrder(p, ready) {
        if (this.cache[p]) return this.cache[p]
        pendingXhr.push(() => { this.cache[p] = orders[p] || []; ready() })
        return null
    },
    snapshot(x) { return Object.assign({}, x) },
    arrange(rows, apps, saved) { return saved.slice() },
}

let loadedCalls = 0
let depth = 0
let customTiles = null
const AppHomeModel = {
    vehicleVariant: 85, region: 5, ecoType: 0, listHomePage: [{ itemID: 1 }, { itemID: 2 }],
    prepareAdvancedDisplayList() {
        // Simulates Qt emitting AllMenuPage1Display.dataChanged synchronously inside prepareAdvancedDisplayList
        if (customTiles) customTiles.refresh(AppHomeModel)
    },
}

const ctx = {
    Layout,
    path: '', loading: false, notifying: false, wantRebuild: false,
    lastModel: null, lastWidth: 12, lastApps: [], cells: 12,
    view: [null, null, null],
    total: { count: 0, rows: [], updateData(r) { this.rows = r; this.count = r.length } },
    display() {},
    loaded() {
        loadedCalls++
        constructMenuModel()
    },
}
ctx.tiles = ctx
vm.createContext(ctx)
vm.runInContext(Object.values(fns).join('\n'), ctx)

function constructMenuModel() {
    depth++
    assert.ok(depth < 10, 'infinite recursion detected in constructMenuModel!')
    customTiles = null
    AppHomeModel.prepareAdvancedDisplayList(12)
    if (ctx.rebuild(AppHomeModel, 12, [])) customTiles = ctx
    depth--
}

// 1. Cold boot with ecoType=0 -> async XHR queued
constructMenuModel()
assert.equal(ctx.path, 'file:///rw_data/eco-home-tiles/layout-85-5-0-12.json')
assert.equal(pendingXhr.length, 1)
pendingXhr.shift()()
assert.equal(customTiles, ctx)
assert.deepEqual(ctx.total.rows, [])

// 2. Late D-Bus ecoType flips 0 -> 1 -> constructMenuModel runs (with synchronous dataChanged inside!)
AppHomeModel.ecoType = 1
constructMenuModel()
assert.equal(ctx.path, 'file:///rw_data/eco-home-tiles/layout-85-5-1-12.json')
assert.equal(pendingXhr.length, 1)
pendingXhr.shift()()
assert.equal(customTiles, ctx)
assert.deepEqual(ctx.total.rows, [99001, 1, 2])

// 3. Even if refresh() is called directly when profile changed & target is cached, notifying guard prevents recursion
AppHomeModel.ecoType = 0
ctx.refresh(AppHomeModel)
assert.equal(ctx.path, 'file:///rw_data/eco-home-tiles/layout-85-5-0-12.json')
assert.ok(loadedCalls >= 3 && depth === 0)
console.log('HomeTiles ecoType 0->1 reload & non-recursion: PASS')
JS
    exit 0
fi
stock=$1
main=HomeScreen/QHMI_HomeScreenMain_Advanced.qml
editor=component/QCustomizedMenuListAllowEmpty.qml
mkdir "$tmp/in" "$tmp/out"
cp -R "$stock/HomeScreen" "$stock/component" "$tmp/in/"
owner=ioniqapp
cc -O2 backend/ioniq-qmlpatch.c -o "$tmp/patch"
mkdir "$tmp/raw"
"$tmp/patch" "$stock" "$tmp/raw"
cp "$tmp/raw/${main##*/}" "$tmp/in/$main"
sh ui/HomeTiles.sh prepare "$tmp/in" "$tmp/out"
for path in "$main" "$editor"; do
    [ "$(grep -cF 'function prepareTiles()' "$tmp/out/$path")" = 1 ]
    [ "$(grep -cF 'HomeControl.rows(' "$tmp/out/$path")" = 1 ]
done
# Reject a firmware variant missing the expected editor save path.
sed 's/saveAllMenuDB/unknownSave/g' "$stock/$editor" > "$tmp/in/$editor"
if sh ui/HomeTiles.sh prepare "$tmp/in" "$tmp/reject" 2>"$tmp/log"; then
    echo "Unexpectedly accepted an unsupported editor" >&2
    exit 1
fi
grep -q 'saveAllMenuDB' "$tmp/log"
echo "Home tile integration passed for $owner"
