const fs = require('fs');
const path = require('path');
const root = path.resolve(__dirname, '..', '..');
const js = fs.readFileSync(path.join(root, 'src', 'web_panel_cdt.js'), 'utf8');
try { new Function(js); console.log('SYNTAX OK'); }
catch (e) { console.log('SYNTAX FAIL: ' + e.message); process.exit(1); }
