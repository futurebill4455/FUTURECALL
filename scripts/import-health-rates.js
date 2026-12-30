#!/usr/bin/env node
'use strict';

// Compatibility wrapper. Large dumps are streamed by import-health-batch.mjs.
const { spawnSync } = require('child_process');
const path = require('path');

const result = spawnSync(process.execPath, [path.join(__dirname, 'import-health-batch.mjs'), ...process.argv.slice(2)], {
  stdio: 'inherit'
});
process.exit(result.status == null ? 1 : result.status);
