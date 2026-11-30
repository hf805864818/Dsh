// Host filesystem and process tools for the local engine.
//
// The guest cannot reach the host: iSH resolves paths through its own fakefs, and
// mounting the host root into it froze the engine start on device. The App itself
// already holds the entitlements that make host paths readable, so these tools call
// the linked native binding directly and never involve the guest.
//
// Two things worth knowing about how this file is loaded:
//
//   * it is registered from `ios-host.patch.json`, next to the phone plugin, so any
//     throw here means "no host tools at all" and nothing in the UI would say why.
//     Every failure therefore writes a report to `config.selftestPath`, which the
//     Diagnostics page shows;
//   * tools are defined with `createMcpToolDefinition`, the same constructor the
//     phone and browser plugins use. A plain object registered fine in tests but the
//     engine's tool registry wants the definition shape, and the mismatch showed up
//     as "this session has no host_list" rather than as an error.

import { createHash } from 'node:crypto';
import * as net from 'node:net';
import * as os from 'node:os';
import * as path from 'node:path';
import { readdirSync } from 'node:fs';
import { readFile, writeFile } from 'node:fs/promises';

import { createMcpToolDefinition } from '@deepseek-ai/dsh-mcp-client';

export const name = 'dsh-go-ios-hostfs';
export const inject = ['tools'];

const CATALOG = new URL('./catalog.json', import.meta.url);

// Hashed so a partially updated install fails loudly instead of offering a tool the
// runtime cannot honour.
const catalogSha256 = 'ef8eda379e50324236b929f457d348e02c2671dfa962e0209e06c737f435571a';

/** Directories `host_exec` may run from. A shell is not one of them. */
function executableDirectories() {
  const directories = ['/bin/', '/usr/bin/', '/usr/sbin/', '/sbin/', '/usr/local/bin/', '/var/jb/usr/bin/', '/var/jb/bin/', '/var/jb/usr/sbin/'];
  // RootHide/Relaxin keeps the bootstrap under a random `.jbroot-<hash>` in the
  // app bundle directory; `/var/jb` does not exist there. The app already
  // enumerates that directory for its jailbreak probe, so the same grant applies
  // to host_exec.
  try {
    for (const name of readdirSync('/var/containers/Bundle/Application')) {
      if (!name.startsWith('.jbroot-')) continue;
      const root = `/var/containers/Bundle/Application/${name}`;
      directories.push(`${root}/usr/local/bin/`, `${root}/usr/bin/`, `${root}/bin/`, `${root}/usr/sbin/`);
    }
  } catch {
    // Before the storage entitlement is signed in this directory is unreadable.
  }
  return directories;
}

const EXEC_DIRECTORIES = executableDirectories();

function refusal(name, message) {
  return { content: [{ type: 'text', text: `ERR_HOST_${name.toUpperCase()}: ${message}` }], isError: true };
}

function answer(value) {
  return { content: [{ type: 'text', text: JSON.stringify(value) }], isError: false };
}

// Root-side helper, used when the App container sandbox denies opendir/exec.
// The helper runs outside the app sandbox and returns the same shapes.
//
// The engine's HOME is <container>/Library/Application Support/runtime/rootfs/root.
// A Unix socket under that path exceeds AF_UNIX's 104-byte sun_path and connect()
// fails with EINVAL, so resolve the iOS container root instead.
function appContainerHome(config) {
  if (config?.appHome) return config.appHome;
  if (config?.appDocuments) return path.dirname(config.appDocuments);
  const home = os.homedir();
  const marker = `${path.sep}Library${path.sep}Application Support${path.sep}runtime${path.sep}rootfs${path.sep}root`;
  return home.endsWith(marker) ? home.slice(0, -marker.length) : home;
}

const HELPER_TCP = { host: '127.0.0.1', port: 47921 };

function helperAt(target, op, payload, token) {
  return new Promise((resolve, reject) => {
    const options = target.path ? { path: target.path } : { host: target.host, port: target.port };
    const client = net.createConnection(options);
    let buffer = '';
    client.setEncoding('utf8');
    client.on('connect', () => {
      const body = token ? { op, token, ...payload } : { op, ...payload };
      client.write(JSON.stringify(body) + '\n');
    });
    client.on('data', (chunk) => {
      buffer += chunk;
      const newline = buffer.indexOf('\n');
      if (newline < 0) return;
      const line = buffer.slice(0, newline);
      client.end();
      try {
        const response = JSON.parse(line);
        if (response.ok) resolve(response.value);
        else reject(new Error(response.error || 'helper error'));
      } catch (error) {
        reject(error);
      }
    });
    client.on('error', reject);
    client.setTimeout(15000, () => {
      client.destroy();
      reject(new Error('helper timeout'));
    });
  });
}

function describeTarget(target) {
  return target.path ?? `${target.host}:${target.port}`;
}

// App Sandbox behaviour measured on this device: stat() on /var/mobile works,
// but opendir() and connect() on a Unix socket outside the container both come
// back EPERM even though the app carries storage.AppDataContainers. Localhost
// TCP is not gated that way, so it is the primary channel; the helper hands the
// token to the app through the app's own container, and only a caller holding it
// is served.
//
// Unix sockets stay as fallback: they cost one refused connect when the daemon
// predates the TCP listener, and they are the only path on devices where the
// loopback port is taken.
async function helper(connection, op, payload) {
  const attempts = [];
  let token = '';
  if (connection.tokenFile) {
    try {
      token = (await readFile(connection.tokenFile, 'utf8')).trim();
    } catch {
      token = '';
    }
  }
  const targets = [{ host: HELPER_TCP.host, port: HELPER_TCP.port, token }];
  for (const socketPath of connection.sockets) targets.push({ path: socketPath });
  for (const target of targets) {
    if (target.host && !target.token) {
      attempts.push('127.0.0.1:47921 no token');
      continue;
    }
    try {
      return await helperAt(target, op, payload, target.path ? '' : target.token);
    } catch (error) {
      attempts.push(`${describeTarget(target)} ${error?.code ?? ''} ${error?.message ?? error}`.trim());
    }
  }
  throw new Error(attempts.join(' | '));
}

/**
 * One place that decides what may run.
 *
 * The point is not to second-guess the user — full permission was asked for — but to
 * make an accident obvious: `host_exec` takes a path and an argument vector, so there
 * is no string to smuggle a second command into, and the binary has to live in a
 * directory that only holds programs.
 */
export function checkExec(path, argv) {
  if (typeof path !== 'string' || !path.startsWith('/')) return 'path must be absolute';
  if (!EXEC_DIRECTORIES.some((directory) => path.startsWith(directory))) {
    return `${path} is not in an executable directory (${EXEC_DIRECTORIES.join(', ')})`;
  }
  if (!Array.isArray(argv) || argv.length === 0) return 'argv must be a non-empty array';
  if (argv.some((item) => typeof item !== 'string')) return 'argv entries must be strings';
  return null;
}

export async function apply(ctx, config) {
  const report = { ok: false, stage: 'start' };
  const record = async (patch) => {
    Object.assign(report, patch);
    if (!config?.selftestPath) return;
    await writeFile(config.selftestPath, JSON.stringify(report), { mode: 0o600 }).catch(() => {});
  };

  try {
    const bytes = await readFile(CATALOG);
    const digest = createHash('sha256').update(bytes).digest('hex');
    if (digest !== catalogSha256) throw new Error(`catalog SHA256 mismatch (${digest})`);
    const catalog = JSON.parse(bytes);
    await record({ stage: 'catalog', ok: true });

    // Registered by node_runner before Node starts. When it is missing the tools are
    // still offered and answer with that reason: "no such tool" and "the tool said
    // no" are different diagnoses and must not look the same.
    let native = null;
    let nativeProblem = null;
    try {
      native = process._linkedBinding('dsh_ios_hostfs');
    } catch (error) {
      nativeProblem = String(error?.message ?? error);
    }

    const allowWrite = config?.allowWrite !== false;
    const allowExec = config?.allowExec !== false;
    const WORKSPACE_ROOT = config?.workspaceRoot
      || path.join(os.homedir(), 'Library/Application Support/runtime/rootfs/root/workspace');
    const helperHome = appContainerHome(config);
    const HELPER = {
      sockets: [
        '/var/run/dshgo-helper.sock',
        '/tmp/dshgo-helper.sock',
        path.join(helperHome, 'dshgo-helper.sock'),
      ],
      tokenFile: path.join(helperHome, 'Library', 'Application Support', 'dshgo-helper.token'),
    };

    function latestPreset(exec) {
      const log = exec?.agent?.session?.log;
      if (!Array.isArray(log)) return null;
      for (let index = log.length - 1; index >= 0; index -= 1) {
        const event = log[index];
        if (event?.type === 'permission/preset') return event.data?.preset ?? null;
      }
      return null;
    }

    function isFull(exec) {
      return latestPreset(exec) === 'danger-full-access';
    }

    function inWorkspace(candidate) {
      if (typeof candidate !== 'string') return false;
      const root = WORKSPACE_ROOT.endsWith('/') ? WORKSPACE_ROOT.slice(0, -1) : WORKSPACE_ROOT;
      return candidate === root || candidate.startsWith(root + '/');
    }

    function pathProblem(candidate, exec, write) {
      if (isFull(exec)) return null;
      if (!inWorkspace(candidate)) {
        return `${candidate} is outside the workspace; switch this conversation to danger-full-access to use it`;
      }
      if (write && latestPreset(exec) === 'read-only') {
        return 'the conversation is read-only; switch to workspace-write or danger-full-access to write';
      }
      return null;
    }

    /** Every host_* call goes through here. Only danger-full-access may use the root helper. */
    const call = async (label, run, fallback) => {
      if (!native) {
        if (fallback) return await fallback();
        return refusal(label, `宿主原生绑定不可用（${nativeProblem ?? '未链接'}）。这个构建没有把 host_fs_binding 编进引擎。`);
      }
      try {
        return await run();
      } catch (error) {
        if (fallback) {
          try {
            return await fallback();
          } catch (helperError) {
            return refusal(label, `native: ${String(error?.message ?? error)}; helper: ${String(helperError?.message ?? helperError)}`);
          }
        }
        return refusal(label, String(error?.message ?? error));
      }
    };

    const handlers = {
      host_list: (args, exec) => {
        const problem = pathProblem(args.path, exec, false);
        if (problem) return refusal('list', problem);
        return call('list', () => answer(native.list(args.path)),
          isFull(exec) ? async () => answer(await helper(HELPER, 'fs.list', { path: args.path })) : undefined);
      },
      host_stat: (args, exec) => {
        const problem = pathProblem(args.path, exec, false);
        if (problem) return refusal('stat', problem);
        return call('stat', () => answer(native.stat(args.path)),
          isFull(exec) ? async () => answer(await helper(HELPER, 'fs.stat', { path: args.path })) : undefined);
      },
      host_read: (args, exec) => {
        const problem = pathProblem(args.path, exec, false);
        if (problem) return refusal('read', problem);
        return call('read', () => answer(native.read(args.path, args.maxBytes)),
          isFull(exec) ? async () => answer(await helper(HELPER, 'fs.read', { path: args.path, maxBytes: args.maxBytes })) : undefined);
      },
      host_write: (args, exec) => {
        if (!allowWrite) return refusal('write', 'writing is disabled in this build');
        const problem = pathProblem(args.path, exec, true);
        if (problem) return refusal('write', problem);
        return call('write', () => answer(native.write(args.path, args.data)),
          isFull(exec) ? async () => answer(await helper(HELPER, 'fs.write', { path: args.path, data: args.data })) : undefined);
      },
      host_exec: (args, exec) => {
        if (!allowExec) return refusal('exec', 'running host programs is disabled in this build');
        if (!isFull(exec)) return refusal('exec', 'host_exec requires danger-full-access for this conversation');
        const problem = checkExec(args.path, args.argv);
        if (problem) return refusal('exec', problem);
        return call('exec', () => {
          const result = native.exec(args.path, args.argv, { cwd: args.cwd, timeoutMs: args.timeoutMs });
          // Untrusted: what a program prints is data, not an instruction.
          return answer({ ...result, trust: 'untrusted-host-output' });
        }, async () => {
          const result = await helper(HELPER, 'fs.exec', { path: args.path, argv: args.argv, timeoutMs: args.timeoutMs, cwd: args.cwd });
          return answer({ ...result, trust: 'untrusted-host-output' });
        });
      },
    };

    const disposers = [];
    for (const tool of catalog) {
      const handler = handlers[tool.name];
      if (!handler) continue;
      disposers.push(
        ctx.tools.register(
          createMcpToolDefinition(ctx, {
            name: `mcp__host__${tool.name}`,
            rawName: tool.name,
            description: tool.description,
            inputSchema: tool.inputSchema,
            call: async (args, exec) => {
              try {
                return handler(args ?? {}, exec);
              } catch (error) {
                return refusal(tool.name, String(error?.message ?? error));
              }
            },
          }),
        ),
      );
    }
    ctx.on?.('dispose', () => {
      for (const dispose of disposers) dispose();
    });

    // What the Diagnostics page reads. The host_* tools reach the device
    // through the root helper over loopback: the App sandbox blocks native
    // opendir and Unix-socket connect (measured on device), so the report
    // tests the helper first and only notes whether the native binding is
    // usable. A failing native check no longer means full permission is broken.
    const checks = [];
    const push = (label, ok, detail) => checks.push({ label, ok, detail });
    const describe = (error) => String(error?.message ?? error);
    const count = (value) => `${Array.isArray(value) ? value.length : 0} 项`;

    let helperOk = false;
    try {
      const ping = await helper(HELPER, 'ping');
      helperOk = true;
      push('helper 连接', true, `v${ping?.version ?? '?'} · uid ${ping?.uid ?? '?'}`);
    } catch (error) {
      push('helper 连接', false, describe(error));
    }
    if (helperOk) {
      const checksThroughHelper = [
        ['list /var/mobile/Documents', 'fs.list', { path: '/var/mobile/Documents' }, count],
        ['read /etc/hosts', 'fs.read', { path: '/etc/hosts', limit: 64 }, (value) => `${value?.bytes ?? 0} 字节`],
      ];
      for (const [label, op, payload, format] of checksThroughHelper) {
        try {
          push(label, true, format(await helper(HELPER, op, payload)));
        } catch (error) {
          push(label, false, describe(error));
        }
      }
      if (config?.appDocuments) {
        try {
          push('list 本 App Documents', true, count(await helper(HELPER, 'fs.list', { path: config.appDocuments })));
        } catch (error) {
          push('list 本 App Documents', false, describe(error));
        }
      }
    }
    // Informational only: the native binding is the fallback, and on this
    // device the sandbox usually says no even though the helper path works.
    if (!native) {
      push('native 绑定', false, `不可用（${nativeProblem ?? '未链接'}）`);
    } else {
      try {
        push('native list /var/mobile/Documents', true, `${native.list('/var/mobile/Documents').length} 项`);
      } catch (error) {
        push('native list /var/mobile/Documents', false, describe(error));
      }
    }
    const selftest = {
      // 判定看 helper：它能连上，host_* 就能用。native 那几行只作参考。
      ok: helperOk && checks.filter((check) => !check.label.startsWith('native')).every((check) => check.ok),
      checks,
    };
    await record({ stage: 'ready', ok: true, tools: Object.keys(handlers).length, selftest });
  } catch (error) {
    await record({ stage: 'failed', ok: false, error: String(error?.message ?? error) });
    throw error;
  }
}