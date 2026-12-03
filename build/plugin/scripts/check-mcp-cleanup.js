const assert = require('node:assert/strict');
const fs = require('node:fs');
const http = require('node:http');
const os = require('node:os');
const path = require('node:path');
const vm = require('node:vm');
const ts = require('typescript');

const stdioServer = String.raw`
let buffer = Buffer.alloc(0);
process.stdin.on('data', (chunk) => {
  buffer = Buffer.concat([buffer, chunk]);
  while (true) {
    const split = buffer.indexOf('\r\n\r\n');
    if (split < 0) return;
    const match = buffer.subarray(0, split).toString().match(/Content-Length:\s*(\d+)/i);
    if (!match) process.exit(2);
    const length = Number(match[1]);
    const start = split + 4;
    if (buffer.length < start + length) return;
    const request = JSON.parse(buffer.subarray(start, start + length).toString());
    buffer = buffer.subarray(start + length);
    let result = {};
    if (request.method === 'tools/list') result = { tools: [{ name: 'release_board_farm_resource' }] };
    if (request.method === 'tools/call') {
      if (request.params.name !== 'release_board_farm_resource' || request.params.arguments.token !== 'token-1') process.exit(3);
      result = JSON.parse(process.env.MCP_TEST_RESULT);
    }
    if (request.id !== undefined) {
      const body = Buffer.from(JSON.stringify({ jsonrpc: '2.0', id: request.id, result }));
      process.stdout.write('Content-Length: ' + body.length + '\r\n\r\n');
      process.stdout.write(body);
    }
  }
});
`;
const resource = { id: 'reservation-1', toolName: 'reserve_board_farm_resource', identifiers: { reservation_token: 'token-1' } };

function loadModule(filename, moduleRequire) {
  const source = fs.readFileSync(filename, 'utf8');
  const { outputText } = ts.transpileModule(source, {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 },
  });
  const exports = {};
  vm.runInNewContext(outputText, { exports, require: moduleRequire, Buffer, process, setTimeout, clearTimeout });
  return exports;
}

function loadCleanupClient() {
  return loadModule(path.join(__dirname, '../src/mcp/McpCleanupClient.ts'), require).McpCleanupClient;
}

async function runWithToolResult(CleanupClient, result, transport) {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'mcp-cleanup-'));
  let fixture;
  try {
    let config;
    if (transport === 'stdio') {
      config = { command: process.execPath, args: ['-e', stdioServer], env: { MCP_TEST_RESULT: JSON.stringify(result) } };
    } else {
      fixture = await startSseServer(result);
      config = { url: fixture.url };
    }
    fs.writeFileSync(path.join(directory, '.mcp.json'), JSON.stringify({ mcpServers: { fixture: config } }));
    return await new CleanupClient().releaseResources(directory, [resource]);
  } finally {
    await fixture?.close();
    fs.rmSync(directory, { recursive: true, force: true });
  }
}

async function startSseServer(toolResult) {
  let stream;
  const service = http.createServer((request, response) => {
    if (request.method === 'GET') {
      stream = response;
      response.writeHead(200, { 'Content-Type': 'text/event-stream', Connection: 'keep-alive' });
      response.write('event: endpoint\ndata: /message\n\n');
      return;
    }
    const chunks = [];
    request.on('data', (chunk) => chunks.push(chunk));
    request.on('end', () => {
      const rpc = JSON.parse(Buffer.concat(chunks).toString());
      if (rpc.method === 'tools/call') {
        assert.equal(rpc.params.name, 'release_board_farm_resource');
        assert.equal(rpc.params.arguments.token, 'token-1');
      }
      response.writeHead(202);
      response.end();
      if (rpc.id !== undefined) {
        stream.write(`data: ${JSON.stringify({ jsonrpc: '2.0', id: rpc.id, result: rpc.method === 'tools/call' ? toolResult : {} })}\n\n`);
      }
    });
  });
  await new Promise((resolve) => service.listen(0, '127.0.0.1', resolve));
  return {
    url: `http://127.0.0.1:${service.address().port}/sse`,
    close: () => new Promise((resolve) => {
      stream?.end();
      service.close(resolve);
    }),
  };
}

function checkResourceTracking(result, resources = [resource], reason = 'clear') {
  const state = new Map([['firmwareTestAgent.opencode.activeResources', resources]]);
  const calls = {};
  const messages = [];
  class CleanupClient {
    async releaseResources(_root, resources) {
      calls.resources = resources;
      return result;
    }
  }
  const deps = {
    vscode: {},
    '../config/ConfigManager': {},
    '../mcp/McpCleanupClient': {},
    '../opencode/OpenCodeConfigAdapter': {},
    '../opencode/OpenCodeService': {},
    '../opencode/OpenCodeRuntime': {},
    '../versions/VersionManager': {},
  };
  const { WebviewProvider } = loadModule(
    path.join(__dirname, '../src/webview/WebviewProvider.ts'),
    (name) => deps[name] || require(name),
  );
  const provider = Object.create(WebviewProvider.prototype);
  provider.configManager = { getRepoRoot: () => '/workspace' };
  provider.mcpCleanup = new CleanupClient();
  provider.activeResources = new Map(resources.map((entry) => [entry.id, entry]));
  provider.cleanupInFlight = false;
  provider.currentRequestCancelled = false;
  provider.toolNames = new Map();
  provider.runSequence = 0;
  provider.activeRunId = 0;
  provider.runtime = { isRunning: () => false, clearSession: () => { calls.sessionCleared = true; } };
  provider.view = { webview: { postMessage: (message) => messages.push(message) } };
  provider.workspaceState = {
    get: (key) => state.get(key),
    update: async (key, value) => value === undefined ? state.delete(key) : state.set(key, value),
  };
  const action = reason === 'clear' ? provider.handleClearChat() : provider.handleStop();
  return action.then(() => {
    assert.equal(Boolean(calls.sessionCleared), reason === 'clear');
    const updates = messages.filter((message) => message.type === 'resourceUpdate');
    assert.equal(calls.resources.length, resources.length);
    if (result.error || result.released !== resources.length) {
      assert.equal(updates.at(-1).state, 'error');
      assert.equal(provider.activeResources.size, resources.length);
      assert.equal(state.get('firmwareTestAgent.opencode.activeResources').length, resources.length);
    } else {
      assert.equal(updates.at(-1).state, reason === 'clear' ? 'idle' : 'running');
      assert.equal(provider.activeResources.size, 0);
      assert.equal(state.has('firmwareTestAgent.opencode.activeResources'), false);
    }
  });
}

async function main() {
  const CleanupClient = loadCleanupClient();
  const cases = [
    {
      name: 'protocol error overrides successful content',
      result: { isError: true, content: [{ type: 'text', text: JSON.stringify({ success: true }) }] },
      released: 0,
      error: /isError=true/,
    },
    {
      name: 'JSON failure payload',
      result: { content: [{ type: 'text', text: JSON.stringify({ success: false, error: 'release denied' }) }] },
      released: 0,
      error: /release denied/,
    },
    {
      name: 'structured failure payload',
      result: { structuredContent: { success: false, message: 'structured release denied' }, content: [] },
      released: 0,
      error: /structured release denied/,
    },
    {
      name: 'ordinary success message',
      result: { content: [{ type: 'text', text: 'resource released successfully' }] },
      released: 1,
    },
    {
      name: 'protocol error overrides structured success',
      result: { isError: true, structuredContent: { success: true }, content: [] },
      released: 0,
      error: /isError=true/,
    },
    {
      name: 'later failure overrides earlier success',
      result: { content: [
        { type: 'text', text: '{"success":true}' },
        { type: 'text', text: '{"success":false}' },
      ] },
      released: 0,
      error: /success=false/,
    },
    {
      name: 'failure overrides conflicting structured success',
      result: { structuredContent: { success: true }, content: [{ type: 'text', text: '{"success":false}' }] },
      released: 0,
      error: /success=false/,
    },
    {
      name: 'ordinary text mentioning errors is not an error flag',
      result: { content: [{ type: 'text', text: 'No error: success=false is only explanatory text' }] },
      released: 1,
    },
    {
      name: 'message property alone is not an error flag',
      result: { content: [{ type: 'text', text: '{"message":"released without error","error":"none"}' }] },
      released: 1,
    },
    {
      name: 'structured success',
      result: { structuredContent: { success: true }, content: [] },
      released: 1,
    },
    {
      name: 'empty legacy result',
      result: {},
      released: 1,
    },
    {
      name: 'plain success payload',
      result: { content: [{ type: 'text', text: JSON.stringify({ success: true, message: 'released' }) }] },
      released: 1,
    },
  ];

  for (const transport of ['stdio', 'sse']) {
    for (const testCase of cases) {
      const actual = await runWithToolResult(CleanupClient, testCase.result, transport);
      assert.equal(actual.released, testCase.released, `${transport}: ${testCase.name}`);
      if (testCase.error) assert.match(actual.error, testCase.error, `${transport}: ${testCase.name}`);
      else assert.equal(actual.error, undefined, `${transport}: ${testCase.name}`);
    }
  }
  for (const reason of ['clear', 'stop']) {
    await checkResourceTracking({ attempted: true, released: 0, error: 'release denied' }, [resource], reason);
    await checkResourceTracking({ attempted: true, released: 1 }, [resource], reason);
    await checkResourceTracking({ attempted: true, released: 1, error: 'partial failure' }, [resource], reason);
    await checkResourceTracking({ attempted: true, released: 1 }, [
      resource, { ...resource, id: 'reservation-2', identifiers: {} },
    ], reason);
  }
  console.log('MCP cleanup checks passed (24 transport cases + 8 resource tracking cases)');
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
