// 自持态 UI 冒烟的客户端替身：连入、经 command_request 驱动探针表单链、断开。
//
// 链是 probe-form -> probe-message -> probe-modal -> probe-cancel；每一条都等前一条的
// modal_form_request 到达并应答后才发下一条命令，请求缺失由步计时显式失败。
// 动作表单按元素序号答 '4'（第二个按钮），消息表单答 'false'（Button2），modal 答
// 'true'（Upper），最后一条回 cancel_reason=closed。
//
// 传输/协议与 Endstone 冒烟相同：根是 transport=nethernet，登录协议号由服务端广告决定；
// 先 ping 取 transport/networkId/协议号，再 skipPing 建连，必要时同步覆盖 protocolVersion。
//
// bedrock-protocol 只装在一处（HOSIHIKARI_BOT_MODULES 指向的 node_modules）：它是验证
// 脚手架，不是交付物。ESM 不读 NODE_PATH，所以按绝对路径引入。
import { pathToFileURL } from 'node:url';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';

const modules = process.env.HOSIHIKARI_BOT_MODULES;
if (!modules) throw new Error('set HOSIHIKARI_BOT_MODULES to the directory holding node_modules');
const bedrock = (await import(pathToFileURL(join(modules, 'bedrock-protocol', 'index.js')).href)).default;
const optionsModule = await import(pathToFileURL(join(modules, 'bedrock-protocol', 'src', 'options.js')).href);
const { Versions, CURRENT_VERSION } = optionsModule.default ?? optionsModule;

const port = Number(process.env.BDS_PORT || 19182);
const username = process.env.BDS_BOT_NAME || 'SmokeBot';

const MARK = process.env.BDS_BOT_MARK || 'r1';
// ui: the form chain below. events: chat rewrite/cancel round trip for the event probe.
const mode = process.env.BDS_BOT_MODE || 'ui';
const events = {
  rewriteSeen: false,
  cancelSent: false,
  cancelLeaked: false,
  finished: false,
  timer: null,
};
let submitted = false;
let messageAnswered = false;
let modalAnswered = false;
let cancelled = false;
let stepTimer = null;

const clearStepTimer = () => {
  if (stepTimer) {
    clearTimeout(stepTimer);
    stepTimer = null;
  }
};

// 拿不到请求就整轮失败：缺的请求比错的值更容易被吞掉。
const armStep = (name, ms = 6000) => {
  clearStepTimer();
  stepTimer = setTimeout(() => {
    console.log('NO_' + name + '_REQUEST');
    console.log('LEAVING');
    leave(1);
  }, ms);
};

const leave = (code) => {
  try {
    client.disconnect();
  } catch {}
  setTimeout(() => process.exit(code), 500);
};

const finishEvents = () => {
  if (events.finished) return;
  events.finished = true;
  if (events.timer) {
    clearTimeout(events.timer);
    events.timer = null;
  }
  const cancelSilent = events.cancelSent && !events.cancelLeaked;
  console.log(`EVENTS_DONE rewriteEcho=[${events.rewriteSeen}] cancelSilent=[${cancelSilent}]`);
  console.log('LEAVING');
  leave(events.rewriteSeen && cancelSilent ? 0 : 1);
};

const nearestVersion = (protocol) => {
  const entries = Object.entries(Versions)
    .map(([version, number]) => [number, version])
    .sort((a, b) => a[0] - b[0]);
  let chosen = entries[0]?.[1] ?? CURRENT_VERSION;
  for (const [number, version] of entries) {
    if (number <= protocol) chosen = version;
  }
  return chosen;
};

// 服务端可能比数据新。先取广告里的协议号：精确命中就用对应版本；否则用不高于它的最新
// 数据版本并把协议号覆盖到登录包上。广告没有协议号时 override 为空。
const resolveTransport = async () => {
  for (let attempt = 1; attempt <= 5; attempt++) {
    try {
      const ad = await bedrock.ping({ host: '127.0.0.1', port, timeout: 1500 });
      const protocol = Number(ad.protocol) || null;
      console.log(
        `PROTOCOL-ADVERTISED protocol=[${protocol ?? ''}] version=[${ad.gameVersion ?? ''}] transport=[${ad.transport ?? ''}]`,
      );
      let version = CURRENT_VERSION;
      let override = null;
      if (protocol) {
        const exact = Object.entries(Versions).find(([, number]) => number === protocol)?.[0];
        if (exact) {
          version = exact;
          console.log(`PROTOCOL-MAPPED version=[${version}]`);
        } else {
          version = nearestVersion(protocol);
          override = protocol;
          const newest = Math.max(...Object.values(Versions));
          console.log(
            `PROTOCOL-UNMAPPED using=[${version}] advertised=[${protocol}]` +
              (protocol > newest ? ' DATA-BEHIND' : ''),
          );
        }
      } else {
        console.log(`PROTOCOL-UNMAPPED using=[${version}] advertised=[]`);
      }
      const transport = ad.transport || process.env.BDS_TRANSPORT || 'raknet';
      return {
        version,
        override,
        transport,
        port: ad.portV4 ?? port,
        nethernet: transport === 'nethernet' ? { networkId: ad.networkId } : null,
      };
    } catch (error) {
      console.log(`PING-RETRY ${attempt} ${error.message}`);
      await new Promise((resolve) => setTimeout(resolve, 1000));
    }
  }
  console.log('PING-FAILED');
  return {
    version: CURRENT_VERSION,
    override: process.env.BDS_PROTOCOL ? Number(process.env.BDS_PROTOCOL) : null,
    transport: process.env.BDS_TRANSPORT || 'raknet',
    port,
    nethernet: null,
  };
};

const route = await resolveTransport();
// skipPing 跳过 createClient 自己的发现，所以 transport 与 networkId 必须显式带上。
const client = bedrock.createClient({
  host: '127.0.0.1',
  port: route.port ?? port,
  username,
  offline: true,
  transport: route.transport,
  skipPing: true,
  version: route.version,
  ...(route.nethernet ? { nethernet: route.nethernet } : {}),
});
// 握手包在连接建立时才排队，这里同步覆盖早于任何一个包。
if (route.override != null) client.options.protocolVersion = route.override;
console.log(`VERSION-USED version=[${route.version}] protocol=[${client.options.protocolVersion}]`);
console.log(`TRANSPORT-USED transport=[${route.transport}] port=[${route.port ?? port}]`);

// 本载体没有更新包；出现 server_settings_response（带本轮 mark）即为异常。
client.on('server_settings_response', (packet) => {
  let data = null;
  try {
    data = JSON.parse(packet.data);
  } catch {}
  const title = data?.title ?? '';
  if (title.includes(MARK)) {
    console.log(`UPDATE-UNEXPECTED id=[${packet.form_id}] title=${JSON.stringify(title)}`);
  }
});

client.on('text', (packet) => {
  const message = packet?.body?.message ?? packet?.message ?? '';
  const text = typeof message === 'string' ? message : (packet?.body ?? message);
  console.log('TEXT ' + JSON.stringify(text));
  if (mode !== 'events' || typeof text !== 'string') return;
  if (text.includes(`REWRITTEN rewrite-me-${MARK}`) && !events.rewriteSeen && !events.cancelSent) {
    events.rewriteSeen = true;
    events.cancelSent = true;
    if (events.timer) {
      clearTimeout(events.timer);
      events.timer = null;
    }
    console.log('EVENT-REWRITE-SEEN');
    say(`cancel-me-${MARK}`);
    // 2 秒窗口内等服务端广播；被取消的那条不该出现。
    events.timer = setTimeout(() => finishEvents(), 2000);
    return;
  }
  if (text.includes(`cancel-me-${MARK}`)) {
    events.cancelLeaked = true;
    console.log('EVENT-CANCEL-LEAKED');
  }
});

const answer = (form_id, data) => {
  client.queue('modal_form_response', {
    form_id,
    has_response_data: true,
    data,
    has_cancel_reason: false,
  });
};

// 该字段在 1.26 之前是 varint（1.19.62 时代是 52），之后才变字符串。
const COMMAND_VERSION = Number(route.version.split('.')[1]) <= 25 ? 52 : 'latest';

const sendCommand = (command, logLine, version = COMMAND_VERSION) => {
  client.queue('command_request', {
    command,
    origin: { type: 'player', uuid: client.profile?.uuid ?? commandId, request_id: '', player_entity_id: client.entityId ?? 0n },
    internal: false,
    version,
  });
  console.log(logLine);
};

// 原版客户端把前导斜杠一起发出去，服务端按整串解析：少了它包会被丢。
const drive = (kind, logLine) => sendCommand(`/ui ${kind} ${MARK}`, logLine);

const commandId = randomUUID();
const say = (message) => {
  // text 包字段顺序是协议前置段：needs_translation/category/type 排在 body 前，少一个就整包错位。
  client.queue('text', {
    needs_translation: false,
    category: 'authored',
    type: 'chat',
    source_name: username,
    message,
    xuid: '',
    platform_chat_id: '',
    has_filtered_message: false,
    filtered_message: '',
  });
  console.log('SAID ' + JSON.stringify(message));
};

// 表格请求自带 form_id；按标题前缀分派，只应答带本轮 mark 的请求。
client.on('modal_form_request', (packet) => {
  let data = null;
  try {
    data = JSON.parse(packet.data);
  } catch {}
  // 标题在线上是 rawtext JSON，按子串判类，别假设是裸字符串。
  const title = typeof data?.title === 'string' ? data.title : JSON.stringify(data?.title ?? '');
  const kind = title.includes('probe-cancel')
    ? 'cancel'
    : title.includes('probe-message')
      ? 'message'
      : title.includes('probe-modal')
        ? 'modal'
        : 'form';
  const elements = Array.isArray(data?.elements) ? data.elements.map((element) => element?.type) : [];
  const ours = title.includes(MARK);
  console.log(
    `FORM-REQUEST id=[${packet.form_id}] kind=[${kind}] type=[${data?.type ?? ''}] elements=[${elements.join(',')}] title=${JSON.stringify(title)}${ours ? ' ours' : ' other'}`,
  );
  if (!ours) return;
  clearStepTimer();

  if (kind === 'form') {
    if (elements.join(',') === 'header,label,divider,button,button') {
      console.log('ELEMENTS-OK');
    } else {
      console.log('ELEMENTS-MISMATCH');
    }
    // 留出探针追问更新并收拒的时间，再答第二个按钮。
    setTimeout(() => {
      answer(packet.form_id, '4');
      submitted = true;
      console.log('FORM-RESPONDED index=4');
      setTimeout(() => {
        drive('message', 'MESSAGE-COMMANDED');
        armStep('MESSAGE');
      }, 1500);
    }, 1200);
    return;
  }

  if (kind === 'message') {
    setTimeout(() => {
      // 线上就是 modal，回包数据是 JSON bool：false 是第二个按钮。
      answer(packet.form_id, 'false');
      messageAnswered = true;
      console.log('FORM-MESSAGE-RESPONDED button=1');
      setTimeout(() => {
        drive('modal', 'MODAL-COMMANDED');
        armStep('MODAL');
      }, 1500);
    }, 1200);
    return;
  }

  if (kind === 'modal') {
    setTimeout(() => {
      // true 是上方的确认按钮。
      answer(packet.form_id, 'true');
      modalAnswered = true;
      console.log('FORM-MODAL-RESPONDED upper');
      setTimeout(() => {
        drive('cancel', 'CANCEL-COMMANDED');
        armStep('CANCEL');
      }, 1500);
    }, 1200);
    return;
  }

  // cancel
  setTimeout(() => {
    client.queue('modal_form_response', {
      form_id: packet.form_id,
      has_response_data: false,
      has_cancel_reason: true,
      cancel_reason: 'closed',
    });
    cancelled = true;
    console.log('FORM-CANCELLED');
    setTimeout(() => {
      console.log('FORMS_DONE');
      console.log('LEAVING');
      leave(submitted && messageAnswered && modalAnswered && cancelled ? 0 : 1);
    }, 1500);
  }, 1200);
});

client.on('spawn', () => {
  console.log('SPAWNED');
  if (mode === 'events') {
    setTimeout(() => {
      say(`rewrite-me-${MARK}`);
      events.timer = setTimeout(() => {
        console.log('NO_REWRITE_ECHO');
        finishEvents();
      }, 10000);
    }, 1200);
    return;
  }
  // 先发一条原版命令确认 command_request 通路，再跑表单链。
  setTimeout(() => sendCommand('/list', 'LIST-COMMANDED'), 400);
  // 探版本：52 是旧 schema 的 varint 猜测（服务端按 zigzag 解成 26），78 = zigzag(39=CurrentVersion)。
  setTimeout(() => sendCommand('/list', 'LIST2-COMMANDED', 78), 700);
  // 探斜杠：不带前导斜杠按当前版本再发一次。
  setTimeout(() => sendCommand('list', 'LIST3-COMMANDED', 78), 1000);
  setTimeout(() => say('probe-hello'), 900);
  setTimeout(() => {
    drive('form', 'FORM-COMMANDED');
    armStep('FORM', 8000);
  }, 2500);
});

client.on('error', (error) => console.log('ERROR ' + error.message));
client.on('kick', (packet) => console.log('KICK ' + JSON.stringify(packet?.reason ?? packet)));
setTimeout(() => {
  console.log('TIMEOUT');
  process.exit(3);
}, 120000);
