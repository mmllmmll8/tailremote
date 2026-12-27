import { t } from './i18n.js';

const BIN_MIC_STOP = 0x07;
const BIN_MIC_AUDIO = 0x08;
const TARGET_SAMPLE_RATE = 16000;
const CHUNK_SAMPLES = 320; // 20 ms @ 16 kHz -> 645 bytes per datagram (well under 1200B MTU)
const HEADER_SIZE = 5;

const WORKLET_CODE = `
class TailRemoteMicProcessor extends AudioWorkletProcessor {
  process(inputs) {
    const input = inputs[0];
    if (input && input[0] && input[0].length > 0) {
      const copy = new Float32Array(input[0].length);
      copy.set(input[0]);
      this.port.postMessage(copy, [copy.buffer]);
    }
    return true;
  }
}
registerProcessor('tailremote-mic', TailRemoteMicProcessor);
`;

export function installMic({ button, getCurrent, getHost, showToast, restoreStageFocus }) {
  let active = false;
  let starting = false;
  let stream = null;
  let audioCtx = null;
  let sourceNode = null;
  let captureNode = null;
  let workletURL = null;
  let seq = 0;
  let resamplePos = 0;
  let chunkBuf = new Int16Array(CHUNK_SAMPLES);
  let chunkLen = 0;
  let activeSession = null;
  let levelDecayTimer = 0;

  function setButtonLevel(level) {
    button.style.setProperty('--mic-level', Math.max(0, Math.min(1, level)).toFixed(2));
  }

  function refresh() {
    const label = button.querySelector('.btnLabel');
    if (label) label.textContent = t('toolbar.mic');
    button.setAttribute('aria-pressed', String(active));
    button.title = active ? t('toolbar.micOff') : t('toolbar.micOn');
  }

  function emitChunk(session) {
    const buf = new ArrayBuffer(HEADER_SIZE + CHUNK_SAMPLES * 2);
    const view = new DataView(buf);
    view.setUint8(0, BIN_MIC_AUDIO);
    view.setUint16(1, seq & 0xffff, true);
    seq = (seq + 1) & 0xffff;
    view.setUint16(3, TARGET_SAMPLE_RATE, true);
    for (let i = 0; i < CHUNK_SAMPLES; i++) {
      view.setInt16(HEADER_SIZE + i * 2, chunkBuf[i], true);
    }
    session?.sendMic?.(buf);
  }

  function pushFloatSamples(samples, inputRate) {
    if (!active || !activeSession) return;
    if (getCurrent() !== activeSession) {
      stop(false);
      return;
    }
    const step = inputRate / TARGET_SAMPLE_RATE;
    let sumSq = 0;
    let pos = resamplePos;
    while (pos < samples.length) {
      const i0 = Math.floor(pos);
      const frac = pos - i0;
      const s0 = samples[i0] || 0;
      const s1 = i0 + 1 < samples.length ? samples[i0 + 1] : s0;
      const v = Math.max(-1, Math.min(1, s0 + (s1 - s0) * frac));
      sumSq += v * v;
      chunkBuf[chunkLen++] = v < 0 ? Math.round(v * 32768) : Math.round(v * 32767);
      if (chunkLen === CHUNK_SAMPLES) {
        emitChunk(activeSession);
        chunkLen = 0;
      }
      pos += step;
    }
    resamplePos = pos - samples.length;
    const rms = samples.length > 0 ? Math.sqrt(sumSq / Math.max(1, samples.length / step)) : 0;
    setButtonLevel(Math.min(1, rms * 5));
    clearTimeout(levelDecayTimer);
    levelDecayTimer = setTimeout(() => setButtonLevel(0), 160);
  }

  function stop(sendStopPacket = true) {
    const prevSession = activeSession;
    const wasActive = active;
    active = false;
    starting = false;
    activeSession = null;
    chunkLen = 0;
    resamplePos = 0;
    clearTimeout(levelDecayTimer);
    setButtonLevel(0);

    if (sendStopPacket && wasActive && prevSession?.sendMic) {
      try {
        prevSession.sendMic(new Uint8Array([BIN_MIC_STOP]).buffer);
      } catch {}
    }
    try {
      if (captureNode) {
        captureNode.onaudioprocess = null;
        if (captureNode.port) captureNode.port.onmessage = null;
        captureNode.disconnect();
      }
    } catch {}
    try {
      sourceNode?.disconnect();
    } catch {}
    if (stream) {
      for (const track of stream.getTracks()) {
        try {
          track.stop();
        } catch {}
      }
    }
    if (audioCtx) {
      try {
        audioCtx.close().catch(() => {});
      } catch {}
    }
    if (workletURL) {
      try {
        URL.revokeObjectURL(workletURL);
      } catch {}
    }
    captureNode = null;
    sourceNode = null;
    stream = null;
    audioCtx = null;
    workletURL = null;
    button.disabled = false;
    refresh();
  }

  async function start() {
    if (active || starting) return;
    const session = getCurrent();
    if (!session?.id) return;

    const micInfo = getHost()?.mic;
    if (micInfo && micInfo.available === false) {
      showToast?.(t('mic.noVirtualDevice'), 5000);
      return;
    }
    if (!window.isSecureContext || !navigator.mediaDevices?.getUserMedia) {
      showToast?.(t('mic.needHttps'), 5000);
      return;
    }

    starting = true;
    button.disabled = true;
    try {
      const mediaStream = await navigator.mediaDevices.getUserMedia({
        audio: {
          echoCancellation: true,
          noiseSuppression: true,
          autoGainControl: true,
          channelCount: 1,
        },
        video: false,
      });
      if (getCurrent() !== session || !starting) {
        for (const track of mediaStream.getTracks()) track.stop();
        return;
      }

      const AudioCtx = window.AudioContext || window.webkitAudioContext;
      if (!AudioCtx) throw new Error(t('mic.unavailable'));
      let ctx;
      try {
        ctx = new AudioCtx({ sampleRate: TARGET_SAMPLE_RATE, latencyHint: 'interactive' });
      } catch {
        ctx = new AudioCtx({ latencyHint: 'interactive' });
      }
      if (ctx.state === 'suspended') {
        await ctx.resume();
      }
      if (getCurrent() !== session || !starting) {
        for (const track of mediaStream.getTracks()) track.stop();
        ctx.close().catch(() => {});
        return;
      }

      const src = ctx.createMediaStreamSource(mediaStream);
      let node;
      if (ctx.audioWorklet && typeof AudioWorkletNode === 'function') {
        const blob = new Blob([WORKLET_CODE], { type: 'application/javascript' });
        workletURL = URL.createObjectURL(blob);
        await ctx.audioWorklet.addModule(workletURL);
        node = new AudioWorkletNode(ctx, 'tailremote-mic', { numberOfInputs: 1, numberOfOutputs: 0 });
        node.port.onmessage = (event) => {
          const data = event.data;
          if (data && data.length) pushFloatSamples(data, ctx.sampleRate);
        };
        src.connect(node);
      } else {
        const proc = ctx.createScriptProcessor(512, 1, 1);
        const silentGain = ctx.createGain();
        silentGain.gain.value = 0;
        proc.onaudioprocess = (event) => {
          const ch = event.inputBuffer.getChannelData(0);
          if (ch && ch.length) pushFloatSamples(ch, ctx.sampleRate);
        };
        src.connect(proc);
        proc.connect(silentGain);
        silentGain.connect(ctx.destination);
        node = proc;
      }

      stream = mediaStream;
      audioCtx = ctx;
      sourceNode = src;
      captureNode = node;
      activeSession = session;
      seq = 0;
      chunkLen = 0;
      resamplePos = 0;
      active = true;
      starting = false;
      button.disabled = false;

      for (const track of mediaStream.getAudioTracks()) {
        track.addEventListener('ended', () => {
          if (active) stop(true);
        }, { once: true });
      }
      refresh();
      const targetName = micInfo?.activeDevice?.name;
      showToast?.(targetName ? t('mic.startedOn', { device: targetName }) : t('mic.started'), 2800);
    } catch (error) {
      stop(false);
      const isDenied = error?.name === 'NotAllowedError' || error?.name === 'PermissionDeniedError';
      showToast?.(isDenied ? t('mic.permissionDenied') : (error?.message || t('mic.failed')), 5000);
    } finally {
      starting = false;
      button.disabled = false;
      refresh();
    }
  }

  button.onclick = async () => {
    if (active) stop(true);
    else await start();
    restoreStageFocus?.(button);
  };

  refresh();
  return {
    get active() { return active; },
    start,
    stop,
    refresh,
  };
}
