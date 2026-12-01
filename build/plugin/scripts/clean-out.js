#!/usr/bin/env node

const fs = require('fs');
const path = require('path');

const outDir = path.resolve(__dirname, '..', 'out');
fs.rmSync(outDir, { recursive: true, force: true });
