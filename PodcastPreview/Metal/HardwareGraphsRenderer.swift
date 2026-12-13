//
//  HardwareGraphsRenderer.swift
//  PodcastPreview
//
//  Created by Chris Izatt on 17/12/2025.
//

import Metal
import MetalKit
import AppKit

/// Minimal Metal renderer for rolling usage graphs (CPU / GPU / RAM)
/// Designed for Big Sur + Intel
final class HardwareGraphsRenderer: NSObject, MTKViewDelegate {

    struct Vertex {
        var position: SIMD2<Float>
        var color: SIMD4<Float>
        // uv.y is 0 at baseline and 1 at the line (top of fill). Used for top-band tinting.
        var uv: SIMD2<Float>
        // The sample value for this x, normalized 0..1 (used to decide if this column is "spiking").
        var level: Float
        // Padding to keep 16-byte alignment similar across Swift/Metal
        var _pad: Float
    }

    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState

    private let buffers = HardwareVertexBuffers()
    private let stateLock = NSLock()
    private var lockedValues: [Float] = []
    private var lockedLineColor: SIMD4<Float> = SIMD4<Float>(0.25, 0.55, 1.0, 1.0)
    private var lockedSmoothingAlpha: Float = 0.40

    /// Normalized history values (0...1)
    var values: [Float] {
        get { locked { lockedValues } }
        set { update(values: newValue, lineColor: lineColor) }
    }

    /// Line color for the graph (RGBA, 0...1). Default is CPU blue.
    var lineColor: SIMD4<Float> {
        get { locked { lockedLineColor } }
        set { locked { lockedLineColor = Self.sanitizedColor(newValue) } }
    }

    /// Display-only smoothing for graph rendering. Lower values smooth more, higher values track raw samples more closely.
    /// This does not alter the underlying history data; it only affects the rendered line/fill shape.
    var smoothingAlpha: Float {
        get { locked { lockedSmoothingAlpha } }
        set { locked { lockedSmoothingAlpha = max(0.05, min(newValue, 1.0)) } }
    }

    init?(mtkView: MTKView) {
        let compilerCache = HardwareMetalCompilerCache.shared
        guard let device = compilerCache.device,
              let queue = compilerCache.commandQueue,
              let pipelineState = compilerCache.pipelineState(
                vertexFunctionName: "graph_vertex",
                fragmentFunctionName: "graph_fragment",
                pixelFormat: .bgra8Unorm,
                blendingMode: .preMultipliedAlpha
              ) else {
            return nil
        }

        self.commandQueue = queue
        self.pipelineState = pipelineState

        mtkView.device = device
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.framebufferOnly = true
        mtkView.isPaused = true
        mtkView.enableSetNeedsDisplay = true
        // 10% opaque black background so underlying UI can subtly show through
        mtkView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0.10)

        // Ensure the backing layer is treated as non-opaque so alpha is respected
        mtkView.wantsLayer = true
        mtkView.layer?.isOpaque = false
        mtkView.layer?.backgroundColor = NSColor.clear.cgColor

        super.init()
        mtkView.delegate = self
    }

    func update(values: [Float], lineColor: SIMD4<Float>, smoothingAlpha: Float? = nil) {
        let sanitizedValues = values.map(Self.sanitizedRatio)
        let sanitizedColor = Self.sanitizedColor(lineColor)

        locked {
            lockedValues = sanitizedValues
            lockedLineColor = sanitizedColor
            if let smoothingAlpha {
                lockedSmoothingAlpha = max(0.05, min(smoothingAlpha, 1.0))
            }
        }
    }

    // MARK: - MTKViewDelegate

    func draw(in view: MTKView) {
        guard let drawable = view.currentDrawable,
              let passDescriptor = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor)
        else { return }

        commandBuffer.label = "HardwareGraphsRenderer.Draw"
        MetalGPUStatsCollector.shared.record(commandBuffer: commandBuffer)

        encoder.setRenderPipelineState(pipelineState)

        let renderState = locked {
            (
                values: lockedValues,
                lineColor: lockedLineColor,
                smoothingAlpha: lockedSmoothingAlpha
            )
        }
        let count = renderState.values.count
        let fillCount = 2 * count
        guard count > 1,
              let vertexBuffer = buffers.acquire(for: commandBuffer, length: 3 * count * MemoryLayout<Vertex>.stride) else {
            encoder.endEncoding()
            commandBuffer.present(drawable)
            commandBuffer.commit()
            return
        }

        let vertices = vertexBuffer.contents().bindMemory(to: Vertex.self, capacity: 3 * count)
        var fill = renderState.lineColor
        fill.w = 0.18
        var level = renderState.values[0]
        let alpha = count > 2 ? renderState.smoothingAlpha : 1
        for index in renderState.values.indices {
            if index > 0 { level = alpha * renderState.values[index] + (1 - alpha) * level }
            let position = -1 + 2 * Float(index) / Float(count - 1)
            let peak = SIMD2<Float>(position, -1 + 2 * level)
            vertices[2 * index] = Vertex(position: SIMD2(position, -1), color: fill, uv: .zero, level: level, _pad: 0)
            vertices[2 * index + 1] = Vertex(position: peak, color: fill, uv: SIMD2(0, 1), level: level, _pad: 0)
            vertices[fillCount + index] = Vertex(position: peak, color: renderState.lineColor, uv: SIMD2(0, 1), level: level, _pad: 0)
        }

        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: fillCount)
        encoder.drawPrimitives(type: .lineStrip, vertexStart: fillCount, vertexCount: count)

        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        // No-op (normalized coordinates)
    }

    private func locked<T>(_ operation: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return operation()
    }

    private nonisolated static func sanitizedRatio(_ value: Float) -> Float {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }

    private nonisolated static func sanitizedColor(_ color: SIMD4<Float>) -> SIMD4<Float> {
        SIMD4<Float>(
            sanitizedChannel(color.x),
            sanitizedChannel(color.y),
            sanitizedChannel(color.z),
            sanitizedChannel(color.w)
        )
    }

    private nonisolated static func sanitizedChannel(_ value: Float) -> Float {
        guard value.isFinite else { return 1 }
        return min(max(value, 0), 1)
    }
}

nonisolated final class HardwareVertexBuffers: @unchecked Sendable {
    // A buffer has one writer until commit, then belongs to the GPU. Only the
    // completion handler may put it back into the locked cache for reuse.
    private struct Slot: @unchecked Sendable {
        let buffer: MTLBuffer
    }

    private let lock = NSLock()
    private var available: Slot?

    func acquire(for command: MTLCommandBuffer, length: Int) -> MTLBuffer? {
        let cached = lock.withLock {
            defer { available = nil }
            return available
        }
        let slot: Slot
        if let cached, cached.buffer.length >= length {
            slot = cached
        } else {
            guard let buffer = command.device.makeBuffer(length: length + length / 5, options: .storageModeShared) else { return nil }
            slot = Slot(buffer: buffer)
        }
        command.addCompletedHandler { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { self.available = slot }
        }
        return slot.buffer
    }
}
