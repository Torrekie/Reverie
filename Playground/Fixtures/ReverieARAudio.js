// Import this file using Share → JSBox. Audio and video never leave the delegate callbacks.
// Only a user tap in the foreground starts an AR session.
let current = null;
let phase = null;
let history = [];
let status = "开始后使用相机和麦克风，最多 60 秒。切换规则后可重置本阶段计数。";
let bridgeReady = false;

function nativeValue(value) {
  // JSBox exposes jsValue even on primitive booleans and numbers.
  if (value !== null && typeof value === "object" && typeof value.jsValue === "function") {
    return value.jsValue();
  }
  return value;
}

function number(value) {
  const n = nativeValue(value);
  if (typeof n !== "number" || !Number.isFinite(n)) throw Error("桥接未返回数值");
  return n;
}

function yes(value) {
  const n = nativeValue(value);
  if (n === true || n === 1) return true;
  if (n === false || n === 0) return false;
  throw Error("桥接未返回布尔值");
}

function loadBridge() {
  if (bridgeReady) return;
  const bundle = $objc("NSBundle").$bundleWithPath("/System/Library/Frameworks/ARKit.framework");
  if (!bundle || !yes(bundle.$load())) throw Error("无法载入系统 ARKit");
  $defc("CMSampleBufferMakeDataReady", "int, void *");
  $defc("CMSampleBufferGetNumSamples", "long, void *");
  $defc("CMSampleBufferGetFormatDescription", "void *, void *");
  $defc("CMFormatDescriptionGetMediaSubType", "unsigned int, void *");
  $defc("CMSampleBufferGetDataBuffer", "void *, void *");
  $defc("CMBlockBufferGetDataLength", "unsigned long, void *");
  $defc("CMBlockBufferCopyDataBytes", "int, void *, unsigned long, unsigned long, void *");
  bridgeReady = true;
}

function newPhase(index) {
  return {index, frames: 0, batches: 0, checked: 0, nonzero: 0, skipped: 0};
}

function counts(p) {
  const result = p.checked ? "已检查 " + p.checked + " 个样本，非零 " + p.nonzero : "尚无可判断静音的样本";
  return "阶段 " + p.index + "　画面 " + p.frames + " 帧，音频 " + p.batches + " 批\n" +
    result + "，未读 " + p.skipped + " 批";
}

function display() {
  const label = $("readout");
  if (label) label.text = [status, ...history.map(counts), ...(phase ? [counts(phase)] : [])].join("\n\n");
}

function finish(message) {
  const run = current;
  if (!run) return;
  current = null;
  if (run.timer) run.timer.invalidate();
  try {
    if (run.session) {
      run.session.$pause();
      run.session.$setDelegate(null);
    }
  } finally {
    if (run.delegate) $objc_release(run.delegate);
    if (run.session) $objc_release(run.session);
    status = message;
    display();
  }
}

// The C bridge handles scalars and opaque pointers. AVAudioFormat checks the
// ASBD through public Objective-C methods; the script never guesses its layout.
function inspect(sample) {
  if (!sample) throw Error("音频委托未传入样本指针");
  const preparation = number(CMSampleBufferMakeDataReady(sample));
  if (preparation !== 0) throw Error("准备音频数据时收到系统错误 " + preparation);
  const frames = number(CMSampleBufferGetNumSamples(sample));
  if (!frames) return false;
  const description = CMSampleBufferGetFormatDescription(sample);
  if (!description || number(CMFormatDescriptionGetMediaSubType(description)) !== 0x6c70636d)
    throw Error("录入格式不是可读取的线性 PCM");
  const formatClass = $objc("AVAudioFormat");
  const format = formatClass.$alloc().$initWithCMAudioFormatDescription(description);
  if (!format) throw Error("无法读取 PCM 格式描述");
  const kind = number(format.$commonFormat());
  const width = [0, 4, 8, 2, 4][kind]; // Float32, Float64, Int16, Int32.
  const channels = number(format.$channelCount());
  const interleaved = yes(format.$isInterleaved());
  if (!width || channels < 1 || channels > 2 || (!interleaved && channels > 1))
    throw Error("当前 PCM 格式或声道排列不支持");
  const canonical = formatClass.$alloc().$initWithCommonFormat_sampleRate_channels_interleaved(
    kind, number(format.$sampleRate()), channels, interleaved);
  if (!canonical || !yes(format.$isEqual(canonical))) throw Error("PCM 格式与标准采样布局不符");
  const block = CMSampleBufferGetDataBuffer(sample);
  const length = frames * channels * width;
  if (!block || frames < 0 || number(CMBlockBufferGetDataLength(block)) !== length)
    throw Error("无法确认 PCM 样本的完整数据长度");

  let nonzero = 0;
  for (let offset = 0; offset < length; offset += 4096) {
    const size = Math.min(4096, length - offset);
    const storage = $objc("NSMutableData").$dataWithLength(size);
    const destination = storage.$mutableBytes();
    if (!destination || number(CMBlockBufferCopyDataBytes(block, offset, size, destination)) !== 0)
      throw Error("无法通过 JSBox 读取本批样本");
    // ISO Latin-1 maps each byte to the same UTF-16 code unit, including NUL.
    const bytes = nativeValue($objc("NSString").$alloc().$initWithData_encoding(storage, 5));
    if (typeof bytes !== "string" || bytes.length !== size) throw Error("JSBox 数据桥未返回完整字节");
    const view = new DataView(Uint8Array.from(bytes, c => c.charCodeAt(0)).buffer);
    for (let i = 0; i < size; i += width) {
      let value;
      // AVAudioCommonFormat is native-endian on this iOS target. Numeric
      // comparison treats negative floating-point zero as silence too.
      if (kind === 1) value = view.getFloat32(i, true);
      else if (kind === 2) value = view.getFloat64(i, true);
      else if (kind === 3) value = view.getInt16(i, true);
      else value = view.getInt32(i, true);
      if (!Number.isFinite(value)) throw Error("PCM 含有无法判定的非有限采样");
      if (value !== 0) nonzero++;
    }
  }
  phase.checked += frames * channels;
  phase.nonzero += nonzero;
  return true;
}

function start() {
  if (current) return;
  const run = {};
  current = run;
  history = [];
  phase = newPhase(1);
  try {
    if ($app.env !== $env.app) throw Error("请在 JSBox 主 App 中打开");
    loadBridge();
    const device = $objc("AVCaptureDevice");
    if (number(device.$authorizationStatusForMediaType("vide")) !== 3 ||
        number(device.$authorizationStatusForMediaType("soun")) !== 3)
      throw Error("请先在系统设置中允许 JSBox 使用相机与麦克风");
    const configClass = $objc("ARWorldTrackingConfiguration");
    if (!yes(configClass.$isSupported())) throw Error("设备不支持 AR 世界追踪");
    const config = configClass.$new();
    config.$setProvidesAudioData(true);
    const session = $objc("ARSession").$new();
    if (!session) throw Error("无法建立 AR 会话");
    $objc_retain(session);
    run.session = session;
    const delegate = $delegate({
      type: "ARSessionDelegate",
      events: {
        "session:didUpdateFrame:": () => { if (current === run) phase.frames++; },
        "session:didOutputAudioSampleBuffer:": (session, sample) => {
          if (current !== run) return;
          phase.batches++;
          try {
            if (!inspect(sample)) phase.skipped++;
          } catch (e) {
            phase.skipped++;
            finish("样本不可读：" + e.message);
          }
        },
        "session:didFailWithError:": (session, error) => {
          if (current === run) finish("AR 已停止，" + nativeValue(error.$domain()) + " " + nativeValue(error.$code()));
        },
        "sessionWasInterrupted:": () => { if (current === run) finish("AR 会话受到中断，已停止"); }
      }
    });
    if (!delegate) throw Error("无法建立 AR 公开委托");
    $objc_retain(delegate); // ARSession.delegate is weak.
    run.delegate = delegate;
    run.session.$setDelegate(run.delegate); // The native default queue is main.
    run.session.$runWithConfiguration(config);
    if (current !== run) return;
    status = "正在检查。可切换规则，然后点「重置阶段计数」。";
    const expires = Date.now() + 60000;
    run.timer = $timer.schedule({interval: 0.5, handler: () => {
      if (current !== run) return;
      if (Date.now() >= expires) finish("已到 60 秒，采集已停止");
      else display();
    }});
    display();
  } catch (e) {
    finish("无法开始：" + e.message);
  }
}

function reset() {
  if (!current) return;
  history.push(phase);
  phase = newPhase(phase.index + 1);
  display();
}

const buttons = [["开始", start], ["重置阶段计数", reset], ["结束", () => finish("已结束")]];
$ui.render({
  props: {title: "AR 麦克风检查", clipsToSafeArea: true},
  events: {disappeared: () => finish("已离开检查页，采集已停止")},
  views: buttons.map(([title, action], i) => ({
    type: "button", props: {title},
    layout: make => {
      make.left.right.inset(16);
      make.top.inset(8 + i * 48);
      make.height.equalTo(44);
    },
    events: {tapped: action}
  })).concat({
    type: "text", props: {id: "readout", editable: false, text: status},
    layout: make => { make.left.right.bottom.inset(12); make.top.inset(156); }
  })
});
$app.listen({
  pause: () => finish("JSBox 已离开前台，采集已停止"),
  exit: () => finish("已结束")
});
