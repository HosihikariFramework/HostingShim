// 冒烟用的最小客户端：连入、说两句、断开。投递冒烟靠它引发 join / chat / leave。
//
// 两句话各有分工：
//   rewrite-me —— 探针把它改写成 "REWRITTEN …"。改的是原生 std::string&，服务端的广播
//                 因此带改后的文本；客户端收到 REWRITTEN 才说明写回真的发生了。
//   cancel-me  —— 探针取消。服务端不广播，客户端收不到原文。
//
// 表单：/probe-form 让探针展示一张带本轮 mark 的表单；收到 modal_form_request 后回按钮 1，
// 再驱动 /probe-cancel，回 closed 取消。两条应答都必须到达探针，客户端才算通过。
//
// bedrock-protocol 只装在一处（HOSIHIKARI_BOT_MODULES 指向的 node_modules），不与仓
// 绑定：它是验证脚手架，不是交付物。ESM 不读 NODE_PATH，所以按绝对路径引入。
import { pathToFileURL } from 'node:url';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';

const modules = process.env.HOSIHIKARI_BOT_MODULES;
if (!modules) throw new Error('set HOSIHIKARI_BOT_MODULES to the directory holding node_modules');
const bedrock = (await import(pathToFileURL(join(modules, 'bedrock-protocol', 'index.js')).href)).default;

const port = Number(process.env.BDS_PORT || 19182);
const username = process.env.BDS_BOT_NAME || 'SmokeBot';
const version = process.env.BDS_VER || undefined;

const MARK = process.env.BDS_BOT_MARK || 'r1';
const REWRITE = 'rewrite-me-' + MARK;
const CANCEL = 'cancel-me-' + MARK;
// The server echoes origin.uuid on the matching command_output, so a random id ties the
// echo to this run and rules out console output produced by anything else.
const commandId = randomUUID();
// 第二个命令用独立 uuid：两条 command_output 各按自己的 id 关联，互不冒充。
const flagId = randomUUID();
let sawFlag = false;
// 表单链路：两条驱动命令共用同一 uuid（它们都不产生 command_output）；点击与取消各记一个到达位。
const formId = randomUUID();
let submitted = false;
let cancelled = false;
let formTimer = null;

const client = bedrock.createClient({
  host: '127.0.0.1',
  port,
  username,
  offline: true,
  ...(version ? { version } : {}),
});

const texts = [];
client.on('text', (packet) => {
  // 只要正文，其余字段服务端会按情填充，不做断言。
  const body = packet?.body?.message ?? packet?.message ?? '';
  texts.push(body);
  console.log('TEXT ' + JSON.stringify(body));
});

// PATCHED-LISTENER
client.on('command_output', (packet) => {
  // output 是消息数组，success / error 变体都把正文放在元素自己的 message_id 上
  //（实测形状为 [{message_id,success,parameters}]）；取不到就整包留证。
  const body = (packet?.output ?? [])
    .map((message) => message?.message_id ?? message?.body?.message_id ?? message?.body?.message ?? '')
    .filter(Boolean)
    .join('; ');
  const mine =
    packet?.origin?.uuid === commandId ? 'CMD-OUT ' : packet?.origin?.uuid === flagId ? 'FLAG-OUT ' : 'OUT-OTHER ';
  const ours = mine === 'OUT-OTHER ' ? ' other' : ' ours';
  if (mine === 'FLAG-OUT ' && body.includes('FLAG-OK')) sawFlag = true;
  console.log(mine + JSON.stringify(body) + ours);
});

// 表单：探针把本轮 mark 放进标题；只应答带 mark 的请求。请求自带 form_id，直接拿它回包。
// 点击回按钮序号字符串；取消回 has_cancel_reason=closed（协议 mapper 的 UserClosed=0）。
client.on('modal_form_request', (packet) => {
  let data = null;
  try { data = JSON.parse(packet.data); } catch {}
  const title = data?.title ?? '';
  const kind = title.startsWith('probe-cancel') ? 'cancel' : 'form';
  const buttons = Array.isArray(data?.elements) ? data.elements.length : -1;
  const ours = title.includes(MARK);
  console.log(`FORM-REQUEST id=[${packet.form_id}] kind=[${kind}] buttons=[${buttons}] title=${JSON.stringify(title)}${ours ? ' ours' : ' other'}`);
  if (!ours) return;
  if (formTimer) {
    clearTimeout(formTimer);
    formTimer = null;
  }
  if (kind === 'cancel') {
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
      leave(sawFlag && submitted && cancelled ? 0 : 1);
    }, 1500);
  } else {
    client.queue('modal_form_response', {
      form_id: packet.form_id,
      has_response_data: true,
      data: '1',
      has_cancel_reason: false,
    });
    submitted = true;
    console.log('FORM-RESPONDED index=1');
    // 取消表单在点击应答之后紧接着驱动。
    setTimeout(() => {
      client.queue('command_request', {
        command: '/probe-cancel ' + MARK,
        origin: { type: 'player', uuid: formId, request_id: '', player_entity_id: client.entityId ?? 0n },
        internal: false,
        version: 'latest',
      });
      console.log('CANCEL-COMMANDED');
    }, 1500);
  }
});

const leave = (code) => {
  try {
    client.disconnect();
  } catch {}
  setTimeout(() => process.exit(code), 500);
};

const say = (message) => {
  // 字段顺序是协议规定的前置段：needs_translation / category / type 排在 body 前面，
  // 少一个整包就按错位解、服务端静默丢弃。category 走 authored；`message_only` 与
  // `/say`、`/me` 两条 command_request 试过都无声。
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
  setTimeout(() => say(REWRITE), 2000);

  // 改写回读：给广播留出往返时间。
  setTimeout(() => {
    const saw = texts.some((t) => t.includes('REWRITTEN') && t.includes(REWRITE));
    console.log((saw ? 'SAW_REWRITE ' : 'NO_REWRITE ') + JSON.stringify(texts));
    say(CANCEL);

    // 取消：同样留往返时间，然后看原文有没有回来。
    setTimeout(() => {
      const heard = texts.some((t) => t.includes(CANCEL));
      console.log((heard ? 'HEARD_CANCEL ' : 'SILENCED ') + JSON.stringify(texts));
      // 玩家来源的命令：版本化字段按 1.26.x 的规矩填（version 是字符串 'latest'，
      // player_entity_id 无条件必填），错了会以一条误导性的 packet_violation 终止连接。
      client.queue('command_request', {
        command: '/probe-cmd 9 ' + MARK,
        origin: { type: 'player', uuid: commandId, request_id: '', player_entity_id: client.entityId ?? 0n },
        internal: false,
        version: 'latest',
      });
      console.log('COMMANDED');
      // 带 flag 的第二个命令：player 来源直跑必须成功（HiddenFromPlayerOrigin 会让玩家来源以权限错误被拒，探针不带该位），
      // 独立 uuid 关联它自己的 command_output。
      setTimeout(() => {
        client.queue('command_request', {
          command: '/probe-flagged ' + MARK,
          origin: { type: 'player', uuid: flagId, request_id: '', player_entity_id: client.entityId ?? 0n },
          internal: false,
          version: 'latest',
        });
        console.log('FLAG-COMMANDED');
        // 回声留往返时间后进表单链路；没有自己的 FLAG-OK 就以失败退出。
        setTimeout(() => {
          console.log(sawFlag ? 'FLAG_REPLY_OURS' : 'NO_FLAG_REPLY');
          if (!sawFlag) {
            console.log('LEAVING');
            leave(1);
            return;
          }
          client.queue('command_request', {
            command: '/probe-form ' + MARK,
            origin: { type: 'player', uuid: formId, request_id: '', player_entity_id: client.entityId ?? 0n },
            internal: false,
            version: 'latest',
          });
          console.log('FORM-COMMANDED');
          // 探针展示成功的话，请求会先到并清掉这个计时器。
          formTimer = setTimeout(() => {
            console.log('NO_FORM_REQUEST');
            console.log('LEAVING');
            leave(1);
          }, 8000);
        }, 4000);
      }, 2000);
    }, 4000);
  }, 3000);
});

client.on('error', (error) => console.log('ERROR ' + error.message));
setTimeout(() => {
  console.log('TIMEOUT');
  process.exit(3);
}, 120000);
