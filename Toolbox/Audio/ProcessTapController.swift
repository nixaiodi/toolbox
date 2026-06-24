// Copyright 2026 Toolbox. All rights reserved.
//
// ProcessTapController.swift
// 基于 macOS Process Tap API 的逐应用音量控制器
//
// 原理：
// 1. 使用 AudioHardwareCreateProcessTap 拦截指定进程的音频输出
// 2. 创建私有聚合设备（Aggregate Device）包裹真实输出设备 + Tap
// 3. 在聚合设备的 IOProc 中读取被拦截的音频，应用音量缩放后写入真实设备
// 4. Tap 的 muteBehavior = .mutedWhenTapped 确保原始音频被静音，避免双重输出
//
// 参考：FineTune (ronitsingh10/FineTune) 的架构设计

import Foundation
import CoreAudio
import Accelerate

/// IOProc C 回调函数（全局函数，避免 Swift 闭包桥接问题）
@available(macOS 14.2, *)
private func MCPProcessTapIOProc(
    device: AudioDeviceID,
    now: UnsafePointer<AudioTimeStamp>,
    inputData: UnsafePointer<AudioBufferList>,
    inputTime: UnsafePointer<AudioTimeStamp>,
    outputData: UnsafeMutablePointer<AudioBufferList>,
    outputTime: UnsafePointer<AudioTimeStamp>,
    clientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let clientData = clientData else { return noErr }
    let cell = Unmanaged<ProcessTapController.VolumeCell>.fromOpaque(clientData).takeUnretainedValue()
    ProcessTapController.processAudio(cell: cell, inputData: inputData, outputData: outputData)
    return noErr
}

/// 单个应用的 Tap 资源
struct TapResources {
    let tapID: AudioObjectID
    let aggregateDeviceID: AudioObjectID
    var ioProcID: AudioDeviceIOProcID?
    let pid: pid_t
    let realDeviceID: AudioDeviceID
    let tapUUID: UUID
}

/// 逐应用音量控制器
@available(macOS 14.2, *)
class ProcessTapController {

    // MARK: - Properties

    /// pid -> TapResources
    private var taps: [pid_t: TapResources] = [:]
    private let lock = NSLock()

    /// pid -> 音量 (0.0 ~ 1.0)，使用 class 引用类型以支持 IOProc 回调中无锁读取
    class VolumeCell {
        var value: Float
        init(_ v: Float) { self.value = v }
    }
    private var volumeCells: [pid_t: VolumeCell] = [:]

    /// IO 处理队列（FineTune 使用 .userInitiated）
    private let ioQueue = DispatchQueue(label: "com.mcp.processTapIO", qos: .userInitiated)

    /// 缓存真实输出设备的 UID
    private var cachedRealDeviceUID: String?
    private var cachedRealDeviceID: AudioDeviceID = 0

    /// IOProc 诊断计数器
    static var ioCallCount: Int = 0
    static var ioInputSampleCount: Int = 0
    private var diagTimer: Timer?

    // MARK: - Init / Deinit

    init() {
        // 每 5 秒输出一次 IOProc 诊断信息
        let timer = Timer(timeInterval: 5.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let calls = ProcessTapController.ioCallCount
            let samples = ProcessTapController.ioInputSampleCount
            let tapCount = self.taps.count
            Logger.info("IOProc diag: calls=\(calls), inputSamples=\(samples), activeTaps=\(tapCount)", module: "ProcessTap")
            ProcessTapController.ioCallCount = 0
            ProcessTapController.ioInputSampleCount = 0
        }
        RunLoop.main.add(timer, forMode: .common)
        diagTimer = timer
    }

    deinit {
        diagTimer?.invalidate()
    }

    // MARK: - Public API

    /// 为指定 PID 创建音频 Tap（开始拦截并控制音量）
    func startTap(for pid: pid_t, audioObjectIDs: [AudioObjectID], volume: Float) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        // 已有 Tap 则只更新音量
        if taps[pid] != nil {
            setVolumeInternal(pid, volume)
            return true
        }

        // 需要至少一个 AudioObjectID
        guard !audioObjectIDs.isEmpty else {
            Logger.warning("ProcessTap: PID \(pid) 没有 AudioObjectID", module: "ProcessTap")
            return false
        }

        Logger.info("ProcessTap: 开始为 PID \(pid) 创建 tap (objectIDs=\(audioObjectIDs), vol=\(String(format: "%.2f", volume)))", module: "ProcessTap")

        // 获取真实输出设备
        let realDeviceID = getRealOutputDeviceID()
        guard realDeviceID != 0 else {
            Logger.error("ProcessTap: 无法获取真实输出设备", module: "ProcessTap")
            return false
        }

        // 获取真实设备 UID
        let deviceUID: String
        if let cached = cachedRealDeviceUID, cachedRealDeviceID == realDeviceID {
            deviceUID = cached
        } else if let uid = getDeviceUID(realDeviceID) {
            cachedRealDeviceUID = uid
            cachedRealDeviceID = realDeviceID
            deviceUID = uid
        } else {
            Logger.error("ProcessTap: 无法获取设备 UID", module: "ProcessTap")
            return false
        }

        // 1. 创建 Tap（使用 stereoMixdownOfProcesses）
        let tapUUID = UUID()
        let tapDesc = CATapDescription(stereoMixdownOfProcesses: audioObjectIDs)
        tapDesc.uuid = tapUUID
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .mutedWhenTapped

        var tapID: AudioObjectID = 0
        var status = AudioHardwareCreateProcessTap(tapDesc, &tapID)
        guard status == noErr else {
            Logger.error("ProcessTap: CreateProcessTap 失败 (status=\(status))", module: "ProcessTap")
            return false
        }
        Logger.info("ProcessTap: tap 创建成功 (tapID=\(tapID), uuid=\(tapUUID))", module: "ProcessTap")

        // 2. 创建聚合设备（关键：TapList 格式必须匹配 FineTune 的方式）
        let aggName = "MCP-\(pid)"
        let aggUID = "com.mcp.agg.\(pid).\(UUID().uuidString.prefix(8))"

        let subDevice: [String: Any] = [
            kAudioSubDeviceUIDKey: deviceUID,
            kAudioSubDeviceDriftCompensationKey: false
        ]

        // TapList 使用字典格式，UID 必须匹配 CATapDescription.uuid
        let subTap: [String: Any] = [
            kAudioSubTapUIDKey: tapUUID.uuidString,
            kAudioSubTapDriftCompensationKey: false
        ]

        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: aggName,
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceMainSubDeviceKey: deviceUID,
            kAudioAggregateDeviceClockDeviceKey: deviceUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: true,  // HAL 需要向所有子设备发送相同音频
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [subDevice],
            kAudioAggregateDeviceTapListKey: [subTap]
        ] as [String: Any]

        Logger.info("ProcessTap: 聚合设备配置: name=\(aggName), uid=\(aggUID), deviceUID=\(deviceUID), tapUUID=\(tapUUID.uuidString)", module: "ProcessTap")

        var aggID: AudioObjectID = 0
        status = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggID)
        guard status == noErr else {
            Logger.error("ProcessTap: CreateAggregateDevice 失败 (status=\(status))", module: "ProcessTap")
            AudioHardwareDestroyProcessTap(tapID)
            return false
        }
        Logger.info("ProcessTap: 聚合设备创建成功 (aggID=\(aggID))", module: "ProcessTap")

        // ★ 关键步骤：等待聚合设备就绪（FineTune 核心逻辑）
        // HAL 需要时间初始化聚合设备的子设备和 tap，期间必须运行 CFRunLoop 处理 HAL 事件
        guard waitUntilReady(aggID, timeout: 2.0) else {
            Logger.error("ProcessTap: 聚合设备在 2 秒内未就绪 (aggID=\(aggID))", module: "ProcessTap")
            AudioHardwareDestroyAggregateDevice(aggID)
            AudioHardwareDestroyProcessTap(tapID)
            return false
        }
        Logger.info("ProcessTap: 聚合设备已就绪", module: "ProcessTap")

        // 3. 注册 IOProc（使用 C 函数指针版本，避免 Swift 闭包->block 桥接问题）
        let cell = VolumeCell(volume)
        volumeCells[pid] = cell

        let cellPtr = Unmanaged.passUnretained(cell).toOpaque()

        var ioProcID: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcID(
            aggID,
            MCPProcessTapIOProc,
            cellPtr,
            &ioProcID
        )

        guard status == noErr, let procID = ioProcID else {
            Logger.error("ProcessTap: CreateIOProcIDWithBlock 失败 (status=\(status))", module: "ProcessTap")
            AudioHardwareDestroyAggregateDevice(aggID)
            AudioHardwareDestroyProcessTap(tapID)
            volumeCells.removeValue(forKey: pid)
            return false
        }
        Logger.info("ProcessTap: IOProc 注册成功 (procID=\(String(describing: procID)))", module: "ProcessTap")

        // 4. 启动 IOProc
        status = AudioDeviceStart(aggID, procID)
        guard status == noErr else {
            Logger.error("ProcessTap: AudioDeviceStart 失败 (status=\(status))", module: "ProcessTap")
            AudioDeviceDestroyIOProcID(aggID, procID)
            AudioHardwareDestroyAggregateDevice(aggID)
            AudioHardwareDestroyProcessTap(tapID)
            volumeCells.removeValue(forKey: pid)
            return false
        }
        Logger.info("ProcessTap: AudioDeviceStart 成功", module: "ProcessTap")

        // 验证启动后设备状态
        var postRunCheck: UInt32 = 0
        var postRunSize = UInt32(MemoryLayout<UInt32>.size)
        var postRunAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectGetPropertyData(aggID, &postRunAddr, 0, nil, &postRunSize, &postRunCheck)
        Logger.info("ProcessTap: 启动后 isRunningSomewhere=\(postRunCheck)", module: "ProcessTap")

        taps[pid] = TapResources(
            tapID: tapID,
            aggregateDeviceID: aggID,
            ioProcID: procID,
            pid: pid,
            realDeviceID: realDeviceID,
            tapUUID: tapUUID
        )

        // 重置诊断计数器
        Self.ioCallCount = 0
        Self.ioInputSampleCount = 0

        Logger.info("ProcessTap: PID \(pid) tap 已启动 (tap=\(tapID), agg=\(aggID))", module: "ProcessTap")
        return true
    }

    /// 停止并销毁指定 PID 的 Tap
    func stopTap(for pid: pid_t) {
        lock.lock()
        let res = taps.removeValue(forKey: pid)
        volumeCells.removeValue(forKey: pid)
        lock.unlock()

        guard let r = res else { return }

        // 严格按顺序销毁（FineTune 文档：顺序错误会导致 HAL 资源泄漏）
        if let proc = r.ioProcID {
            AudioDeviceStop(r.aggregateDeviceID, proc)
            AudioDeviceDestroyIOProcID(r.aggregateDeviceID, proc)
        }
        AudioHardwareDestroyAggregateDevice(r.aggregateDeviceID)
        AudioHardwareDestroyProcessTap(r.tapID)

        Logger.info("ProcessTap: PID \(pid) tap 已销毁", module: "ProcessTap")
    }

    /// 停止所有 Tap
    func stopAllTaps() {
        lock.lock()
        let allPids = Array(taps.keys)
        lock.unlock()
        for pid in allPids {
            stopTap(for: pid)
        }
    }

    /// 设置指定 PID 的音量 (0.0 ~ 1.0)
    func setVolume(for pid: pid_t, volume: Float) {
        lock.lock()
        setVolumeInternal(pid, volume)
        lock.unlock()
    }

    /// 检查指定 PID 是否有活跃的 Tap
    func hasTap(for pid: pid_t) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return taps[pid] != nil
    }

    // MARK: - Internal

    private func setVolumeInternal(_ pid: pid_t, _ volume: Float) {
        let clamped = max(0.0, min(1.0, volume))
        if let cell = volumeCells[pid] {
            cell.value = clamped
        }
    }

    // MARK: - Audio Processing (IOProc 回调)

    /// C 函数指针回调（AudioDeviceIOProc）
    private static func ioProcCallback(
        device: AudioDeviceID,
        now: UnsafePointer<AudioTimeStamp>,
        inputData: UnsafePointer<AudioBufferList>,
        inputTime: UnsafePointer<AudioTimeStamp>,
        outputData: UnsafeMutablePointer<AudioBufferList>,
        outputTime: UnsafePointer<AudioTimeStamp>,
        clientData: UnsafeMutableRawPointer?
    ) -> OSStatus {
        guard let clientData = clientData else { return noErr }
        let cell = Unmanaged<VolumeCell>.fromOpaque(clientData).takeUnretainedValue()
        processAudio(cell: cell, inputData: inputData, outputData: outputData)
        return noErr
    }

    /// 处理音频：从 tap 读取输入，应用音量，写入输出
    /// 使用 UnsafeMutableAudioBufferListPointer（FineTune 方式）
    static func processAudio(
        cell: VolumeCell,
        inputData: UnsafePointer<AudioBufferList>,
        outputData: UnsafeMutablePointer<AudioBufferList>
    ) {
        // 诊断计数
        ioCallCount += 1

        let vol = cell.value

        // 使用 AudioBufferListPointer 安全访问可变长 buffer 数组
        let inputBuffers = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: inputData)
        )
        let outputBuffers = UnsafeMutableAudioBufferListPointer(outputData)

        let inputBufferCount = inputBuffers.count
        let outputBufferCount = outputBuffers.count

        // 遍历输出 buffer，映射到对应的输入 buffer
        for outputIndex in 0..<outputBufferCount {
            let outputBuffer = outputBuffers[outputIndex]
            guard let outputDataPtr = outputBuffer.mData else { continue }

            // 映射输入 buffer（FineTune 策略：多输入时从末尾对齐）
            let inputIndex: Int
            if inputBufferCount > outputBufferCount {
                inputIndex = inputBufferCount - outputBufferCount + outputIndex
            } else {
                inputIndex = min(outputIndex, inputBufferCount - 1)
            }

            let inputBuffer = inputBuffers[inputIndex]
            guard let inputDataPtr = inputBuffer.mData else {
                // 无输入数据，静音输出
                memset(outputDataPtr, 0, Int(outputBuffer.mDataByteSize))
                continue
            }

            let inputSamples = inputDataPtr.assumingMemoryBound(to: Float.self)
            let outputSamples = outputDataPtr.assumingMemoryBound(to: Float.self)

            let inputChannels = max(1, Int(inputBuffer.mNumberChannels))
            let outputChannels = max(1, Int(outputBuffer.mNumberChannels))
            let inputSampleCount = Int(inputBuffer.mDataByteSize) / MemoryLayout<Float>.size
            let outputSampleCount = Int(outputBuffer.mDataByteSize) / MemoryLayout<Float>.size
            let inputFrameCount = inputSampleCount / inputChannels
            let outputFrameCount = outputSampleCount / outputChannels
            let frameCount = min(inputFrameCount, outputFrameCount)

            // 诊断：累计输入样本数
            if outputIndex == 0 {
                ioInputSampleCount += inputSampleCount
            }

            if inputChannels == outputChannels {
                // 通道数相同：直接逐帧应用音量
                let totalSamples = frameCount * inputChannels
                for frame in 0..<frameCount {
                    let base = frame * inputChannels
                    for ch in 0..<inputChannels {
                        let idx = base + ch
                        var sample = inputSamples[idx] * vol
                        // 软削波
                        if sample > 1.0 { sample = 1.0 }
                        else if sample < -1.0 { sample = -1.0 }
                        outputSamples[idx] = sample
                    }
                }
                // 填充剩余输出为 0
                if totalSamples < outputSampleCount {
                    memset(outputDataPtr + totalSamples * MemoryLayout<Float>.size,
                           0,
                           (outputSampleCount - totalSamples) * MemoryLayout<Float>.size)
                }
                _ = totalSamples // suppress warning
            } else {
                // 通道数不同：立体声 -> 多声道映射
                for frame in 0..<frameCount {
                    let inBase = frame * inputChannels
                    let outBase = frame * outputChannels

                    if inputChannels == 2 && outputChannels > 2 {
                        // 立体声输入 -> 多声道输出：L/R 放到前两个通道
                        outputSamples[outBase] = inputSamples[inBase] * vol
                        outputSamples[outBase + 1] = inputSamples[inBase + 1] * vol
                        for ch in 2..<outputChannels {
                            outputSamples[outBase + ch] = 0.0
                        }
                    } else if inputChannels == 1 && outputChannels > 1 {
                        // 单声道输入 -> 多声道输出
                        let mono = inputSamples[inBase] * vol
                        outputSamples[outBase] = mono
                        outputSamples[outBase + 1] = mono
                        for ch in 2..<outputChannels {
                            outputSamples[outBase + ch] = 0.0
                        }
                    } else {
                        // 通用：复制 min(inCh, outCh) 通道，其余静音
                        let copyCh = min(inputChannels, outputChannels)
                        for ch in 0..<copyCh {
                            outputSamples[outBase + ch] = inputSamples[inBase + ch] * vol
                        }
                        for ch in copyCh..<outputChannels {
                            outputSamples[outBase + ch] = 0.0
                        }
                    }
                }
                // 填充剩余帧为 0
                let writtenFrames = frameCount
                if writtenFrames < outputFrameCount {
                    let startSample = writtenFrames * outputChannels
                    let remainingSamples = outputSampleCount - startSample
                    if remainingSamples > 0 {
                        memset(outputDataPtr + startSample * MemoryLayout<Float>.size,
                               0,
                               remainingSamples * MemoryLayout<Float>.size)
                    }
                }
            }
        }
    }

    // MARK: - Device Helpers

    /// 等待聚合设备就绪（FineTune 核心方法）
    /// 在创建聚合设备后必须调用，HAL 需要时间连接子设备和 tap
    /// CFRunLoopRunInMode 用于处理 HAL 异步事件，这是聚合设备初始化的关键
    private func waitUntilReady(_ deviceID: AudioObjectID, timeout: TimeInterval = 2.0) -> Bool {
        let deadline = CFAbsoluteTimeGetCurrent() + timeout
        var pollCount = 0

        while CFAbsoluteTimeGetCurrent() < deadline {
            // 检查设备是否 alive
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsAlive,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var isAlive: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &isAlive)

            pollCount += 1
            if status == noErr && isAlive != 0 {
                Logger.info("ProcessTap: 设备就绪 (polls=\(pollCount), isAlive=\(isAlive))", module: "ProcessTap")
                return true
            }

            // ★ 关键：处理 HAL 事件（聚合设备初始化依赖 CFRunLoop）
            CFRunLoopRunInMode(.defaultMode, 0.01, false)
        }

        Logger.error("ProcessTap: 设备未就绪 (polls=\(pollCount))", module: "ProcessTap")
        return false
    }

    /// 获取当前默认输出设备 ID
    private func getRealOutputDeviceID() -> AudioDeviceID {
        var deviceID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID
        )
        return status == noErr ? deviceID : 0
    }

    /// 获取设备的 UID
    private func getDeviceUID(_ deviceID: AudioDeviceID) -> String? {
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfStr)
        guard status == noErr, let str = cfStr else { return nil }
        return str.takeRetainedValue() as String
    }
}
