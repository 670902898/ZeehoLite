// Static wiring checks for the iOS widget editor. Model tests exercise the values.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const read = path => readFileSync(new URL('../../' + path, import.meta.url), 'utf8');
const common = 'app-shell/composeApp/src/commonMain';
const page = read(common + '/kotlin/io/github/lswlc33/zeehocoui/ui/SystemSurfacesPage.kt');
for (const locale of ['values-zh', 'values']) {
    const resources = read(common + '/composeResources/' + locale + '/strings_widgets.xml');
    for (const size of ['4×2', '4×4']) {
        // matchAll yields [full, key, text]; filtering on the key would never find a size label.
        const labels = [...resources.matchAll(/<string name="(widget_\w+)">([^<]+)<\/string>/g)]
            .filter(([, , text]) => text.includes(size) && !text.includes(size === '4×2' ? '4×4' : '4×2'));
        assert.ok(labels.some(([, key]) => page.includes('Res.string.' + key)),
            locale + ' has no separate ' + size + ' editor label on the widget settings page');
    }
}
