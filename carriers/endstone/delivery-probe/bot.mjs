// 冒烟用的最小客户端：连入、说六句、断开。投递冒烟靠它引发 join / chat / leave 并驱动表单。
//
// 命令链先跑：player 来源的 command_request 触发 CMD/FLAG，probe-admin 必须被权限拒绝。
// 之后表单链仍由聊天行驱动：
//   rewrite-me-<mark> —— 探针把它改写成 "REWRITTEN …"。0.11.16 的钩子在覆盖 event.message 之后才比较，
//                       改写不回广播；所以写回由探针的原生回读（READBACK）断言，客户端侧的原文广播只钉现状。
//   cancel-me-<mark>  —— 探针取消；客户端收不到原文。
//   go-form-<mark>    —— 探针显示带元素 [header,label,divider,button,button] 的动作表单；本载体
//                        没有表单侧更新，探针 500ms 后的 TryUpdate 必须被拒（UPDATE-REFUSED），
//                        客户端也不得收到任何 server_settings_response。等 1.2s 后答元素序号 '4'。
//   go-message-<mark> —— 消息表单，答 JSON bool 'false'（Button2）。
//   go-modal-<mark>   —— 同一个 MessageForm，答 'true'（selection 0 → Upper，不是 LL 的布尔语义）。
//   go-cancel-<mark>  —— 回 closed 取消。
//
// 传输/协议：根是 transport=nethernet，且登录协议号要由服务端广告决定；所以先 ping 取
// transport/networkId/协议号，再 skipPing 建连，必要时同步覆盖 protocolVersion（早于任何包）。
//
// bedrock-protocol 只装在一处（HOSIHIKARI_BOT_MODULES 指向的 node_modules），不与仓绑定：
// 它是验证脚手架，不是交付物。ESM 不读 NODE_PATH，所以按绝对路径引入。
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
const REWRITE = 'rewrite-me-' + MARK;
const CANCEL = 'cancel-me-' + MARK;
const commandId = randomUUID();
const flagId = randomUUID();
const adminId = randomUUID();

let sawRewrite = false;
let silenced = false;
let submitted = false;
let messageAnswered = false;
let modalAnswered = false;
let cancelled = false;
let sawCmdOk = false;
let sawFlagOk = false;
let sawAdminDenied = false;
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

const texts = [];
const bodyText = (packet) => {
  // 命令回包可能不是裸字符串（rawtext/translate 是 JSON 对象），序列化兜底再匹配。
  const message = packet?.body?.message ?? packet?.message ?? '';
  return typeof message === 'string' ? message : JSON.stringify(packet?.body ?? message);
};

client.on('text', (packet) => {
  // 只要正文，其余字段服务端会按情填充，不做断言。
  const body = bodyText(packet);
  texts.push(body);
  console.log('TEXT ' + JSON.stringify(body));
  if (body.includes('CMD-OK ' + MARK)) sawCmdOk = true;
  if (body.includes('FLAG-OK ' + MARK)) sawFlagOk = true;
  if (/permission|commands\.generic\.error\.permissions/i.test(body)) sawAdminDenied = true;
});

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

const answer = (form_id, data) => {
  client.queue('modal_form_response', {
    form_id,
    has_response_data: true,
    data,
    has_cancel_reason: false,
  });
};

// 表格请求自带 form_id；按标题前缀分派，只应答带本轮 mark 的请求。
client.on('modal_form_request', (packet) => {
  let data = null;
  try {
    data = JSON.parse(packet.data);
  } catch {}
  // Endstone 可能把标题序列化成 rawtext JSON，按子串判类，别假设是裸字符串。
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
    // 留出一个往返再看更新是否被拒；本载体不发更新包。
    setTimeout(() => {
      answer(packet.form_id, '4');
      submitted = true;
      console.log('FORM-RESPONDED index=4');
      setTimeout(() => {
        say('go-message-' + MARK);
        console.log('MESSAGE-SAID');
        armStep('MESSAGE');
      }, 1500);
    }, 1200);
    return;
  }

  if (kind === 'message') {
    setTimeout(() => {
      // MessageForm 在线上就是 modal，回包数据是 JSON bool：false 是第二个按钮。
      answer(packet.form_id, 'false');
      messageAnswered = true;
      console.log('FORM-MESSAGE-RESPONDED button=1');
      setTimeout(() => {
        say('go-modal-' + MARK);
        console.log('MODAL-SAID');
        armStep('MODAL');
      }, 1500);
    }, 1200);
    return;
  }

  if (kind === 'modal') {
    setTimeout(() => {
      // 同一个 MessageForm：true 是 selection 0，适配器把它映射成 Upper。
      answer(packet.form_id, 'true');
      modalAnswered = true;
      console.log('FORM-MODAL-RESPONDED value=0');
      setTimeout(() => {
        say('go-cancel-' + MARK);
        console.log('CANCEL-SAID');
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
      leave(
        silenced && submitted && messageAnswered && modalAnswered && cancelled && sawCmdOk && sawFlagOk
          ? 0
          : 1,
      );
    }, 1500);
  }, 1200);
});

const drive = (command, origin, logLine) => {
  client.queue('command_request', {
    command,
    origin: { type: 'player', uuid: origin, request_id: '', player_entity_id: client.entityId ?? 0n },
    internal: false,
    version: 'latest',
  });
  console.log(logLine);
};

const say = (message) => {
  // 字段顺序是协议规定的前置段：needs_translation / category / type 排在 body 前面，
  // 少一个整包就按错位解、服务端静默丢弃。category 走 authored。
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

client.on('spawn', () => {
  console.log('SPAWNED');
  // 命令链先跑：CMD 回执与 FLAG 回执是退出条件，ADMIN 的拒绝只记日志、由脚本断言。
  setTimeout(() => {
    drive('/probe-cmd 9 ' + MARK, commandId, 'COMMANDED');
    setTimeout(() => {
      drive('/probe-flagged ' + MARK, flagId, 'FLAG-COMMANDED');
      setTimeout(() => {
        drive('/probe-admin ' + MARK, adminId, 'ADMIN-COMMANDED');
        setTimeout(() => {
          console.log(sawAdminDenied ? 'ADMIN-DENIED' : 'NO_ADMIN_DENIAL');
        }, 2500);
      }, 800);
    }, 800);
  }, 500);
  setTimeout(() => say(REWRITE), 2000);

  // 改写回读：广播可能晚于第二句，所以先把取消发出去，下一拍再一起判两条。
  setTimeout(() => say(CANCEL), 3000);

  setTimeout(() => {
    const saw = texts.some((t) => t.includes('REWRITTEN') && t.includes(REWRITE));
    sawRewrite = saw;
    console.log((saw ? 'SAW_REWRITE ' : 'NO_REWRITE ') + JSON.stringify(texts));
    // 取消：留往返时间后看原文有没有回来。
    setTimeout(() => {
      const heard = texts.some((t) => t.includes(CANCEL));
      silenced = !heard;
      console.log((heard ? 'HEARD_CANCEL ' : 'SILENCED ') + JSON.stringify(texts));
      // 表单链由聊天行驱动；请求没来时步计时会显式失败。
      setTimeout(() => {
        say('go-form-' + MARK);
        console.log('FORM-SAID');
        armStep('FORM', 8000);
      }, 500);
    }, 4000);
  }, 4500);
});

client.on('error', (error) => console.log('ERROR ' + error.message));
client.on('kick', (packet) => console.log('KICK ' + JSON.stringify(packet?.reason ?? packet)));
setTimeout(() => {
  console.log('TIMEOUT');
  process.exit(3);
}, 120000);
