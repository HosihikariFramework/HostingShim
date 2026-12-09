// 冒烟用的最小客户端：连入、说两句、断开。投递冒烟靠它引发 join / chat / leave。
//
// 两句话各有分工：
//   rewrite-me —— 探针把它改写成 "REWRITTEN …"。改的是原生 std::string&，服务端的广播
//                 因此带改后的文本；客户端收到 REWRITTEN 才说明写回真的发生了。
//   cancel-me  —— 探针取消。服务端不广播，客户端收不到原文。
//
// 表单链路由 bot 串行驱动、每条命令各自重置计时器：
//   probe-form —— 初始包不答；等探针 500ms 后 TryUpdate 换新 id 的
//                 server_settings_response，断言新 id ≠ 初始 id 后只答更新包自己的
//                 form_id，数据是元素序号 '4'（第二个按钮）。元素次序必须是
//                 [header, label, divider, button, button]。
//   probe-message —— 回 '1'，断言 FORM-MESSAGE-SUBMIT 为 Button2。
//   probe-modal   —— 回 'true'，断言 FORM-MODAL-SUBMIT 为 Upper。
//   probe-cancel  —— 回 closed 取消。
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
// 表单驱动命令都不产生 command_output，各用独立 uuid 以免混淆。
const formId = randomUUID();
const messageId = randomUUID();
const modalId = randomUUID();
const cancelId = randomUUID();
let sawFlag = false;
let initialFormId = null;
let updateId = null;
let updateAnswered = false;
let submitted = false;
let messageAnswered = false;
let modalAnswered = false;
let cancelled = false;
let formTimer = null;
let updateTimer = null;
let stepTimer = null;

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

const clearFormTimer = () => {
  if (formTimer) {
    clearTimeout(formTimer);
    formTimer = null;
  }
};

const clearStepTimer = () => {
  if (stepTimer) {
    clearTimeout(stepTimer);
    stepTimer = null;
  }
};

const armStep = (name) => {
  clearStepTimer();
  stepTimer = setTimeout(() => {
    console.log('NO_' + name + '_REQUEST');
    console.log('LEAVING');
    leave(1);
  }, 6000);
};

const drive = (command, origin, logLine) => {
  client.queue('command_request', {
    command,
    origin: { type: 'player', uuid: origin, request_id: '', player_entity_id: client.entityId ?? 0n },
    internal: false,
    version: 'latest',
  });
  console.log(logLine);
};

const answer = (form_id, data) => {
  client.queue('modal_form_response', {
    form_id,
    has_response_data: true,
    data,
    has_cancel_reason: false,
  });
};

// 更新包到了，且初始包已知：断言换号后只答更新自己的 form_id。
const finishUpdate = () => {
  if (updateAnswered) return;
  if (updateId === initialFormId) {
    console.log('UPDATE-SAME-ID');
  } else {
    console.log(`FORM-UPDATE-CONFIRMED old=[${initialFormId}] new=[${updateId}]`);
  }
  answer(updateId, '4');
  updateAnswered = true;
  submitted = true;
  console.log('FORM-RESPONDED index=4');
  setTimeout(() => {
    drive('/probe-message ' + MARK, messageId, 'MESSAGE-COMMANDED');
    armStep('MESSAGE');
  }, 1500);
};

// 更新走 server_settings_response（sendUpdate 每次换新 id），初始包走 modal_form_request。
client.on('server_settings_response', (packet) => {
  let data = null;
  try { data = JSON.parse(packet.data); } catch {}
  const title = data?.title ?? '';
  const ours = title.includes(MARK);
  console.log(`FORM-UPDATE id=[${packet.form_id}] title=${JSON.stringify(title)}${ours ? ' ours' : ' other'}`);
  if (!ours) return;
  updateId = packet.form_id;
  if (updateTimer) {
    clearTimeout(updateTimer);
    updateTimer = null;
  }
  if (initialFormId === null) {
    console.log('UPDATE-BEFORE-REQUEST');
    return;
  }
  finishUpdate();
});

// 表格请求自带 form_id；按标题前缀分派，只应答带本轮 mark 的请求。
client.on('modal_form_request', (packet) => {
  let data = null;
  try { data = JSON.parse(packet.data); } catch {}
  const title = data?.title ?? '';
  const kind = title.startsWith('probe-cancel')
    ? 'cancel'
    : title.startsWith('probe-message')
      ? 'message'
      : title.startsWith('probe-modal')
        ? 'modal'
        : 'form';
  const elements = Array.isArray(data?.elements) ? data.elements.map((element) => element?.type) : [];
  const ours = title.includes(MARK);
  console.log(
    `FORM-REQUEST id=[${packet.form_id}] kind=[${kind}] type=[${data?.type ?? ''}] elements=[${elements.join(',')}] title=${JSON.stringify(title)}${ours ? ' ours' : ' other'}`,
  );
  if (!ours) return;
  clearFormTimer();

  if (kind === 'form') {
    if (initialFormId !== null) {
      console.log('DUPLICATE-FORM-REQUEST');
      return;
    }
    initialFormId = packet.form_id;
    console.log(elements.join(',') === 'header,label,divider,button,button' ? 'ELEMENTS-OK' : 'ELEMENTS-MISMATCH');
    // 初始包不答：探针半秒后发更新，只答更新。
    updateTimer = setTimeout(() => {
      console.log('NO_FORM_UPDATE');
      console.log('LEAVING');
      leave(1);
    }, 2500);
    if (updateId !== null) {
      finishUpdate();
    }
    return;
  }

  if (kind === 'message') {
    clearStepTimer();
    answer(packet.form_id, '1');
    messageAnswered = true;
    console.log('FORM-MESSAGE-RESPONDED button=1');
    setTimeout(() => {
      drive('/probe-modal ' + MARK, modalId, 'MODAL-COMMANDED');
      armStep('MODAL');
    }, 1500);
    return;
  }

  if (kind === 'modal') {
    clearStepTimer();
    answer(packet.form_id, 'true');
    modalAnswered = true;
    console.log('FORM-MODAL-RESPONDED value=true');
    setTimeout(() => {
      drive('/probe-cancel ' + MARK, cancelId, 'CANCEL-COMMANDED');
    }, 1500);
    return;
  }

  // cancel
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
    leave(sawFlag && submitted && messageAnswered && modalAnswered && cancelled ? 0 : 1);
  }, 1500);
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

  // 改写回读：广播可能晚于第二句，所以先把取消发出去，下一拍再一起判两条。
  setTimeout(() => say(CANCEL), 3000);

  setTimeout(() => {
    const saw = texts.some((t) => t.includes('REWRITTEN') && t.includes(REWRITE));
    console.log((saw ? 'SAW_REWRITE ' : 'NO_REWRITE ') + JSON.stringify(texts));
    // 取消：留往返时间后看原文有没有回来。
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
          drive('/probe-form ' + MARK, formId, 'FORM-COMMANDED');
          // 探针展示成功的话，请求会先到并清掉这个计时器。
          formTimer = setTimeout(() => {
            console.log('NO_FORM_REQUEST');
            console.log('LEAVING');
            leave(1);
          }, 8000);
        }, 4000);
      }, 2000);
    }, 4000);
  }, 4500);
});

client.on('error', (error) => console.log('ERROR ' + error.message));
setTimeout(() => {
  console.log('TIMEOUT');
  process.exit(3);
}, 120000);
