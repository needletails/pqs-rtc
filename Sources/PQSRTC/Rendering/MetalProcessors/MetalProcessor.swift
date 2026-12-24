//
//  MetalProcessor.swift
//  pqs-rtc
//
//  Copyright (c) 2025 NeedleTails Organization.
//
//  This project is licensed under the MIT License.
//
//  See the LICENSE file for more information.
//
//
//  This file is part of the PQSRTC SDK, which provides
//  Frame Encrypted VoIP Capabilities
//

#if os(iOS) || os(macOS)
@preconcurrency import Metal
@preconcurrency import MetalPerformanceShaders
@preconcurrency import CoreVideo
import CoreImage
import Foundation
import NeedleTailLogger

/// How a frame is fitted into the view that shows it.
enum ScaleMode: Sendable {
    case aspectFitVertical, aspectFitHorizontal, aspectFill, none
}

/// Converts camera and decoded call frames to RGB Metal textures sized for their view, and
/// applies appearance softening to camera frames.
actor MetalProcessor {

    enum MetalScalingErrors: Error, Sendable {
        case metalNotSupported, failedToCreateTextureCache, failedToCreateTextureCacheFromImage, failedToCreateTexture, failedToUnwrapTexture, failedToGetTexture, errorSettingUpEncoder, errorSettingUpCommandQueue, shaderFunctionNotFound, failedToCreateOutputPixelBuffer, failedToCreatePixelBufferPool, failedToLockPixelBuffer, failedToCreatePipeline
    }

    /// `.trace` minimum so `log(level: .trace, …)` is not filtered by the logger threshold.
    private static let traceLogger = NeedleTailLogger("[MetalProcessor:RemoteVideo]", level: .trace)

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let library: MTLLibrary
    let textureCache: CVMetalTextureCache

    // Reuse CVPixelBufferPools by (format, width, height) to avoid per-call pool creation.
    private struct PixelBufferPoolKey: Hashable, Sendable {
        let pixelFormat: OSType
        let width: Int
        let height: Int
        let metalCompatible: Bool
    }
    private var pixelBufferPoolCache: [PixelBufferPoolKey: CVPixelBufferPool] = [:]
    func pixelBufferPool(
        pixelFormat: OSType,
        width: Int,
        height: Int,
        metalCompatible: Bool
    ) throws -> CVPixelBufferPool {
        let key = PixelBufferPoolKey(
            pixelFormat: pixelFormat,
            width: width,
            height: height,
            metalCompatible: metalCompatible
        )
        if let existing = pixelBufferPoolCache[key] { return existing }

        var attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        if metalCompatible {
            attributes[kCVPixelBufferMetalCompatibilityKey as String] = true
        }

        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        guard status == kCVReturnSuccess, let created = pool else {
            throw MetalScalingErrors.failedToCreatePixelBufferPool
        }
        pixelBufferPoolCache[key] = created
        return created
    }
    private var ycbcrToRgbKernelPipeline: MTLComputePipelineState?
    private var twoVUYToRgbKernelPipeline: MTLComputePipelineState?
    private var i420ToRgbKernelPipeline: MTLComputePipelineState?
    lazy var textureRenderContext: CIContext = {
        CIContext(
            mtlDevice: device,
            options: [
                .useSoftwareRenderer: false,
                .cacheIntermediates: false
            ]
        )
    }()
    private var didLogIOSCVPixelBufferConversion = false
    private var didLogIOSI420Conversion = false
    private var i420PlaneUploadLogCount = 0

    init() {
        do {
            guard let device = MTLCreateSystemDefaultDevice() else {
                throw MetalScalingErrors.metalNotSupported
            }
            self.device = device
            self.library = try Self.makeShaderLibrary(device: device)
            guard let commandQueue = device.makeCommandQueue() else {
                throw MetalScalingErrors.errorSettingUpCommandQueue
            }
            self.commandQueue = commandQueue

            var cache: CVMetalTextureCache?
            guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess,
                  let unwrapped = cache else {
                throw MetalScalingErrors.failedToCreateTextureCache
            }
            self.textureCache = unwrapped
        } catch {
            fatalError("Metal Not Supported: \(error)")
        }
    }

    /// Loads PQSRTC's shaders. SwiftPM's native build ships the `.metal` source without a compiled
    /// library, so that source is compiled at run time there.
    static func makeShaderLibrary(device: MTLDevice) throws -> MTLLibrary {
#if SWIFT_PACKAGE
        let bundle = Bundle.module
#else
        let bundle = Bundle(for: RTCSession.self)
#endif
        do {
            return try device.makeDefaultLibrary(bundle: bundle)
        } catch {
            guard let shaderURL = bundle.url(forResource: "RenderingShaders", withExtension: "metal") else {
                throw error
            }
            return try device.makeLibrary(source: String(contentsOf: shaderURL, encoding: .utf8), options: nil)
        }
    }

    func createTexture(from pixelBuffer: CVPixelBuffer, device: MTLDevice) throws -> MTLTexture {
        var texture: CVMetalTexture?
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        // Use the actor-scoped cache (much cheaper than re-creating per call).
        let textureCache = self.textureCache
        guard CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            pixelBuffer,
            nil,
            .bgra8Unorm,
            width,
            height,
            0,
            &texture) == kCVReturnSuccess else {
            throw MetalScalingErrors.failedToCreateTextureCacheFromImage
        }
        guard let texture = texture else {
            throw MetalScalingErrors.failedToUnwrapTexture
        }
        guard let metalTexture = CVMetalTextureGetTexture(texture) else {
            throw MetalScalingErrors.failedToGetTexture
        }
        return metalTexture
    }

    private func createTextureViaCoreImage(from pixelBuffer: CVPixelBuffer) throws -> MTLTexture {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]

        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw MetalScalingErrors.failedToCreateTexture
        }

        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        textureRenderContext.render(
            ciImage,
            to: texture,
            commandBuffer: nil,
            bounds: CGRect(x: 0, y: 0, width: width, height: height),
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        return texture
    }

    /// This method uses the Accelerate Framework into rder to set up the conversion of YUV data to RGB data

    fileprivate func convert2VUYToRGB(
        cvPixelBuffer: CVPixelBuffer,
        device: MTLDevice
    ) throws -> MTLTexture {
        let cache = self.textureCache

        // Lock the base address of the CVPixelBuffer
        guard kCVReturnSuccess == CVPixelBufferLockBaseAddress(cvPixelBuffer, .readOnly) else {
            throw MetalScalingErrors.failedToLockPixelBuffer
        }

        defer {
            // Always unlock the CVPixelBuffer
            CVPixelBufferUnlockBaseAddress(cvPixelBuffer, .readOnly)
        }

        // Create a Metal texture for the interleaved YUV data
        let yuvTexture = try createMTLTextureForPlane(
            cvPixelBuffer: cvPixelBuffer,
            planeIndex: 0, // Only one plane for 2vuy
            textureCache: cache,
            format: .bgrg422, // Adjust format as needed for your shader
            device: device)

        // Create a Metal texture for RGB output
        let rgbTextureDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: CVPixelBufferGetWidth(cvPixelBuffer),
            height: CVPixelBufferGetHeight(cvPixelBuffer),
            mipmapped: false)
        rgbTextureDescriptor.usage = [.shaderRead, .shaderWrite]

        guard let rgbTexture = device.makeTexture(descriptor: rgbTextureDescriptor) else {
            throw MetalScalingErrors.failedToCreateTexture
        }

        // Create a Metal compute pipeline with a shader that converts YUV to RGB
        if twoVUYToRgbKernelPipeline == nil {
            twoVUYToRgbKernelPipeline = try createComputePipeline(device: device, shaderName: "ycbcrToRGBKernel")
        }

        // Set up a command buffer and encoder
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let computeEncoder = commandBuffer.makeComputeCommandEncoder() else {
            throw MetalScalingErrors.errorSettingUpEncoder
        }

        guard let twoVUYToRgbKernelPipeline = twoVUYToRgbKernelPipeline else {
            throw MetalScalingErrors.failedToCreatePipeline
        }

        // Set textures and encode the compute shader
        computeEncoder.setComputePipelineState(twoVUYToRgbKernelPipeline)
        computeEncoder.setTexture(yuvTexture, index: 0) // Use the interleaved YUV texture
        computeEncoder.setTexture(rgbTexture, index: 1) // Output RGB texture

        let w = twoVUYToRgbKernelPipeline.threadExecutionWidth
        let h = max(1, twoVUYToRgbKernelPipeline.maxTotalThreadsPerThreadgroup / w)
        let threadsPerThreadgroup = MTLSize(width: w, height: h, depth: 1)
        let threadsPerGrid = MTLSize(width: rgbTexture.width, height: rgbTexture.height, depth: 1)
        computeEncoder.dispatchThreads(threadsPerGrid, threadsPerThreadgroup: threadsPerThreadgroup)
        defer {
            computeEncoder.endEncoding()
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
        }

        // Return the RGB texture
        return rgbTexture
    }

    func convertYUVToRGB(
        cvPixelBuffer: CVPixelBuffer,
        device: MTLDevice
    ) throws -> MTLTexture {
        let cache = self.textureCache

        // Lock the base address of the CVPixelBuffer
        guard kCVReturnSuccess == CVPixelBufferLockBaseAddress(cvPixelBuffer, .readOnly) else {
            throw MetalScalingErrors.failedToLockPixelBuffer
        }

        defer {
            // Always unlock the CVPixelBuffer
            CVPixelBufferUnlockBaseAddress(cvPixelBuffer, .readOnly)
        }

        // Create Metal textures for Y and UV planes
        let yTexture = try createMTLTextureForPlane(
            cvPixelBuffer: cvPixelBuffer,
            planeIndex: 0,
            textureCache: cache,
            format: .r8Unorm,
            device: device)

        let uvTexture = try createMTLTextureForPlane(
            cvPixelBuffer: cvPixelBuffer,
            planeIndex: 1,
            textureCache: cache,
            format: .rg8Unorm,
            device: device)

        // Create a Metal texture for RGB output
        let rgbTextureDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: CVPixelBufferGetWidth(cvPixelBuffer),
            height: CVPixelBufferGetHeight(cvPixelBuffer),
            mipmapped: false)
        rgbTextureDescriptor.usage = [.shaderRead, .shaderWrite]

        guard let rgbTexture = device.makeTexture(descriptor: rgbTextureDescriptor) else {
            throw MetalScalingErrors.failedToCreateTexture
        }

        // Create a Metal compute pipeline with a shader that converts YUV to RGB
        if ycbcrToRgbKernelPipeline == nil {
            ycbcrToRgbKernelPipeline = try createComputePipeline(device: device, shaderName: "ycbcrToRgb")
        }
        // Set up a command buffer and encoder
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let computeEncoder = commandBuffer.makeComputeCommandEncoder() else {
            throw MetalScalingErrors.errorSettingUpEncoder
        }

        guard let ycbcrToRgbKernelPipeline = ycbcrToRgbKernelPipeline else {
            throw MetalScalingErrors.failedToCreatePipeline
        }
        // Set textures and encode the compute shader
        computeEncoder.setComputePipelineState(ycbcrToRgbKernelPipeline)
        computeEncoder.setTexture(yTexture, index: 0)
        computeEncoder.setTexture(uvTexture, index: 1)
        computeEncoder.setTexture(rgbTexture, index: 2)

        let w = ycbcrToRgbKernelPipeline.threadExecutionWidth
        let h = max(1, ycbcrToRgbKernelPipeline.maxTotalThreadsPerThreadgroup / w)
        let threadsPerThreadgroup = MTLSize(width: w, height: h, depth: 1)
        let threadsPerGrid = MTLSize(width: rgbTexture.width, height: rgbTexture.height, depth: 1)
        defer {
            computeEncoder.endEncoding()
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
        }
        computeEncoder.dispatchThreads(threadsPerGrid, threadsPerThreadgroup: threadsPerThreadgroup)

        // Return the RGB texture
        return rgbTexture
    }

    func convertPlanar420ToRGB(
        cvPixelBuffer: CVPixelBuffer,
        device: MTLDevice
    ) throws -> MTLTexture {
        let cache = self.textureCache

        guard kCVReturnSuccess == CVPixelBufferLockBaseAddress(cvPixelBuffer, .readOnly) else {
            throw MetalScalingErrors.failedToLockPixelBuffer
        }
        defer { CVPixelBufferUnlockBaseAddress(cvPixelBuffer, .readOnly) }

        let yTexture = try createMTLTextureForPlane(
            cvPixelBuffer: cvPixelBuffer,
            planeIndex: 0,
            textureCache: cache,
            format: .r8Unorm,
            device: device
        )

        let uTexture = try createMTLTextureForPlane(
            cvPixelBuffer: cvPixelBuffer,
            planeIndex: 1,
            textureCache: cache,
            format: .r8Unorm,
            device: device
        )

        let vTexture = try createMTLTextureForPlane(
            cvPixelBuffer: cvPixelBuffer,
            planeIndex: 2,
            textureCache: cache,
            format: .r8Unorm,
            device: device
        )

        let rgbTextureDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: CVPixelBufferGetWidth(cvPixelBuffer),
            height: CVPixelBufferGetHeight(cvPixelBuffer),
            mipmapped: false
        )
        rgbTextureDescriptor.usage = [.shaderRead, .shaderWrite]

        guard let rgbTexture = device.makeTexture(descriptor: rgbTextureDescriptor) else {
            throw MetalScalingErrors.failedToCreateTexture
        }

        if i420ToRgbKernelPipeline == nil {
            i420ToRgbKernelPipeline = try createComputePipeline(device: device, shaderName: "i420ToRgb")
        }

        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let computeEncoder = commandBuffer.makeComputeCommandEncoder() else {
            throw MetalScalingErrors.errorSettingUpEncoder
        }

        guard let i420ToRgbKernelPipeline else {
            throw MetalScalingErrors.failedToCreatePipeline
        }

        computeEncoder.setComputePipelineState(i420ToRgbKernelPipeline)
        computeEncoder.setTexture(yTexture, index: 0)
        computeEncoder.setTexture(uTexture, index: 1)
        computeEncoder.setTexture(vTexture, index: 2)
        computeEncoder.setTexture(rgbTexture, index: 3)

        let w = i420ToRgbKernelPipeline.threadExecutionWidth
        let h = max(1, i420ToRgbKernelPipeline.maxTotalThreadsPerThreadgroup / w)
        let threadsPerThreadgroup = MTLSize(width: w, height: h, depth: 1)
        let threadsPerGrid = MTLSize(width: rgbTexture.width, height: rgbTexture.height, depth: 1)
        computeEncoder.dispatchThreads(threadsPerGrid, threadsPerThreadgroup: threadsPerThreadgroup)
        defer {
            computeEncoder.endEncoding()
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
        }

        return rgbTexture
    }

    func createMTLTextureForPlane(
        cvPixelBuffer: CVPixelBuffer,
        planeIndex: Int,
        textureCache: CVMetalTextureCache,
        format: MTLPixelFormat,
        device: MTLDevice
    ) throws -> MTLTexture {
        // Create a Metal texture from the CVPixelBuffer plane
        let width = CVPixelBufferGetWidthOfPlane(cvPixelBuffer, planeIndex)
        let height = CVPixelBufferGetHeightOfPlane(cvPixelBuffer, planeIndex)

        var cvTexture: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            cvPixelBuffer,
            nil,
            format,
            width,
            height,
            planeIndex,
            &cvTexture) == kCVReturnSuccess else {
            throw MetalScalingErrors.failedToCreateTextureCacheFromImage
        }

        if let cvTexture = cvTexture, let metalTexture = CVMetalTextureGetTexture(cvTexture) {
            return metalTexture
        } else {
            throw MetalScalingErrors.failedToGetTexture
        }
    }

    func createComputePipeline(device: MTLDevice, shaderName: String) throws -> MTLComputePipelineState {
        guard let shaderFunction = library.makeFunction(name: shaderName) else {
            throw MetalScalingErrors.shaderFunctionNotFound
        }
        return try device.makeComputePipelineState(function: shaderFunction)
    }

    struct ScaledInfo: Sendable {
        var size: CGSize
        var scaleX: CGFloat
        var scaleY: CGFloat
        init(size: CGSize, scaleX: CGFloat, scaleY: CGFloat) {
            self.size = size
            self.scaleX = scaleX
            self.scaleY = scaleY
        }
    }

    func createSize(for scaleMode: ScaleMode = .none,
                           originalSize: CGSize,
                           desiredSize: CGSize,
                           aspectRatio: CGFloat = 0) -> ScaledInfo {
        var size = CGSize()
        var scaleX: CGFloat = 1.0
        var scaleY: CGFloat = 1.0
        switch scaleMode {
        case .aspectFitVertical:
            //This is correct for vertical, don't change it
            size.width = aspectRatio != 0 ? desiredSize.height * aspectRatio : desiredSize.width
            size.height = desiredSize.height

            if originalSize.width > originalSize.height {
                size.height = desiredSize.height
                if aspectRatio != 0 {
                    size.width = size.height * aspectRatio
                } else {
                    size.width = desiredSize.width
                }
            }

        case .aspectFitHorizontal:
            size.width = desiredSize.width
            size.height = aspectRatio != 0 ? desiredSize.width / aspectRatio : desiredSize.height

            // If fitting by width would overflow vertically (common for portrait video inside
            // landscape call tiles), clamp by height instead so the aspect ratio stays correct.
            if size.height > desiredSize.height {
                size.height = desiredSize.height
                if aspectRatio != 0 {
                    size.width = desiredSize.height * aspectRatio
                } else {
                    size.width = desiredSize.width
                }
            }

        case .aspectFill:
            let widthScale = desiredSize.width / max(originalSize.width, 1)
            let heightScale = desiredSize.height / max(originalSize.height, 1)
            let fillScale = max(widthScale, heightScale)
            size.width = originalSize.width * fillScale
            size.height = originalSize.height * fillScale

        case .none:
            size.width = originalSize.width
            size.height = originalSize.height
        }

        scaleX = originalSize.width > 0 ? size.width / originalSize.width : 1
        scaleY = originalSize.height > 0 ? size.height / originalSize.height : 1
        return ScaledInfo(size: size, scaleX: scaleX, scaleY: scaleY)
    }

    func getAspectRatio(width: CGFloat, height: CGFloat) -> CGFloat {
        guard height != 0 else { return 0 }
        return width / height
    }

    func createMetalImage(
        fromPixelBuffer pixelBuffer: CVPixelBuffer? = nil,
        fromI420Buffer i420: EngineI420Buffer? = nil,
        parentBounds: CGSize,
        scaleInfo: ScaledInfo,
        aspectRatio: CGFloat
    ) throws -> MTLTexture {
        if let pixelBuffer = pixelBuffer {
            var texture: MTLTexture!
            #if os(iOS)
            // Route iOS CVPixelBuffer conversion by concrete source format.
            // Remote fallback path feeds NV12 buffers here; use the Metal NV12 shader path directly.
            let pixelFormatType = CVPixelBufferGetPixelFormatType(pixelBuffer)
            let planeCount = CVPixelBufferGetPlaneCount(pixelBuffer)
            if pixelFormatType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                || pixelFormatType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                || planeCount == 2 {
                texture = try convertYUVToRGB(
                    cvPixelBuffer: pixelBuffer,
                    device: self.device
                )
            } else if pixelFormatType == kCVPixelFormatType_420YpCbCr8Planar
                        || pixelFormatType == kCVPixelFormatType_420YpCbCr8PlanarFullRange
                        || planeCount == 3 {
                texture = try convertPlanar420ToRGB(
                    cvPixelBuffer: pixelBuffer,
                    device: self.device
                )
            } else if pixelFormatType == kCVPixelFormatType_32BGRA {
                texture = try createTexture(from: pixelBuffer, device: self.device)
            } else {
                // Keep CI as a compatibility fallback for uncommon formats.
                texture = try createTextureViaCoreImage(from: pixelBuffer)
            }
            if PQSRTCDiagnostics.remoteVideoTraceLoggingEnabled, didLogIOSCVPixelBufferConversion == false {
                didLogIOSCVPixelBufferConversion = true
                let srcW = CVPixelBufferGetWidth(pixelBuffer)
                let srcH = CVPixelBufferGetHeight(pixelBuffer)
                let traceLine = "[MetalProcessor] iOS CV->Metal srcFormat=\(pixelFormatType) srcPlanes=\(planeCount) " +
                    "srcSize=\(srcW)x\(srcH) " +
                    "dstTextureFormat=\(texture.pixelFormat.rawValue) dstTextureSize=\(texture.width)x\(texture.height) " +
                    "parentBounds=\(parentBounds) scaleX=\(scaleInfo.scaleX) scaleY=\(scaleInfo.scaleY)"
                Self.traceLogger.log(
                    level: .trace,
                    message: Message(stringLiteral: traceLine)
                )
            }
            #else
            let pixelFormatType = CVPixelBufferGetPixelFormatType(pixelBuffer)
            let planeCount = CVPixelBufferGetPlaneCount(pixelBuffer)
            if pixelFormatType == kCVPixelFormatType_422YpCbCr8 {
                texture = try convert2VUYToRGB(
                    cvPixelBuffer: pixelBuffer,
                    device: self.device)
            } else if pixelFormatType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                        || pixelFormatType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                        || planeCount == 2 {
                texture = try convertYUVToRGB(
                    cvPixelBuffer: pixelBuffer,
                    device: self.device)
            } else if pixelFormatType == kCVPixelFormatType_420YpCbCr8Planar
                        || pixelFormatType == kCVPixelFormatType_420YpCbCr8PlanarFullRange
                        || planeCount == 3 {
                texture = try convertPlanar420ToRGB(
                    cvPixelBuffer: pixelBuffer,
                    device: self.device)
            } else if pixelFormatType == kCVPixelFormatType_32BGRA {
                texture = try createTexture(from: pixelBuffer, device: self.device)
            } else {
                throw NSError(
                    domain: "MetalProcessor",
                    code: Int(pixelFormatType),
                    userInfo: [
                        NSLocalizedDescriptionKey: "Unsupported CVPixelBuffer format \(pixelFormatType) with \(planeCount) planes"
                    ]
                )
            }
            #endif

            return try resizeImage(
                sourceTexture: texture,
                parentBounds: parentBounds,
                scaleInfo: scaleInfo,
                aspectRatio: aspectRatio)
        } else if let i420 = i420 {
            let texture = try createi420Texture(from: i420, device: self.device)
            return try resizeImage(
                sourceTexture: texture,
                parentBounds: parentBounds,
                scaleInfo: scaleInfo,
                aspectRatio: aspectRatio
            )
        } else {
            throw MetalScalingErrors.failedToCreateTexture
        }
    }

    func resizeImage(
        sourceTexture: MTLTexture,
        parentBounds: CGSize,
        scaleInfo: ScaledInfo,
        aspectRatio: CGFloat
    ) throws -> MTLTexture {

        let filter = MPSImageLanczosScale(device: device)

        // DESTINATION NEEDS TO BE SIZE OF PARENT VIEW (Metal rejects 0×0 descriptors).
        let destW = max(1, Int(ceil(parentBounds.width)))
        let destH = max(1, Int(ceil(parentBounds.height)))
        let destTextureDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: sourceTexture.pixelFormat,
                                                                             width: destW,
                                                                             height: destH,
                                                                             mipmapped: false)
        destTextureDescriptor.usage = [.shaderRead, .shaderWrite]
        guard let destTexture = device.makeTexture(descriptor: destTextureDescriptor) else {
            throw MetalScalingErrors.failedToCreateTexture
        }

        let translateX = (Double(destTextureDescriptor.width) - Double(sourceTexture.width) * scaleInfo.scaleX) / 2
        let translateY = (Double(destTextureDescriptor.height) - Double(sourceTexture.height) * scaleInfo.scaleY) / 2

        var transform = MPSScaleTransform(
            scaleX: scaleInfo.scaleX,
            scaleY: scaleInfo.scaleY,
            translateX: translateX,
            translateY: translateY
        )
        guard let commandBuffer = commandQueue.makeCommandBuffer() else { throw MetalScalingErrors.errorSettingUpCommandQueue }
        withUnsafePointer(to: &transform) { transformPtr in
            filter.scaleTransform = transformPtr
        filter.encode(commandBuffer: commandBuffer,
                      sourceTexture: sourceTexture,
                      destinationTexture: destTexture)
        }
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        return destTexture
    }
}

// MARK: - I420

extension MetalProcessor {
    struct I420Textures: Sendable {
        var yTexture: MTLTexture
        var uTexture: MTLTexture
        var vTexture: MTLTexture
        init(yTexture: MTLTexture, uTexture: MTLTexture, vTexture: MTLTexture) {
            self.yTexture = yTexture
            self.uTexture = uTexture
            self.vTexture = vTexture
        }
    }

    func createi420Texture(from i420Buffer: EngineI420Buffer, device: MTLDevice) throws -> MTLTexture {
        let yPlane = i420Buffer.dataY
        let uPlane = i420Buffer.dataU
        let vPlane = i420Buffer.dataV

        let textures = try createMetalTexturesFromYUVPlanes(
            yData: yPlane,
            uData: uPlane,
            vData: vPlane,
            yStride: Int(i420Buffer.strideY),
            uStride: Int(i420Buffer.strideU),
            vStride: Int(i420Buffer.strideV),
            width: Int(i420Buffer.width),
            height: Int(i420Buffer.height),
            device: device
        )
        let rgbTextureDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: Int(i420Buffer.width),
            height: Int(i420Buffer.height),
            mipmapped: false
        )
        rgbTextureDescriptor.usage = [.shaderRead, .shaderWrite]
        guard let rgbTexture = device.makeTexture(descriptor: rgbTextureDescriptor) else {
            throw MetalScalingErrors.failedToCreateTexture
        }

        if i420ToRgbKernelPipeline == nil {
            i420ToRgbKernelPipeline = try createComputePipeline(device: device, shaderName: "i420ToRgb")
        }
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let computeEncoder = commandBuffer.makeComputeCommandEncoder() else {
            throw MetalScalingErrors.errorSettingUpEncoder
        }
        guard let i420ToRgbKernelPipeline = i420ToRgbKernelPipeline else {
            throw MetalScalingErrors.failedToCreatePipeline
        }
        computeEncoder.setComputePipelineState(i420ToRgbKernelPipeline)
        computeEncoder.setTexture(textures.yTexture, index: 0)
        computeEncoder.setTexture(textures.uTexture, index: 1)
        computeEncoder.setTexture(textures.vTexture, index: 2)
        computeEncoder.setTexture(rgbTexture, index: 3)

        let w = i420ToRgbKernelPipeline.threadExecutionWidth
        let h = max(1, i420ToRgbKernelPipeline.maxTotalThreadsPerThreadgroup / w)
        let threadsPerThreadgroup = MTLSize(width: w, height: h, depth: 1)
        let threadsPerGrid = MTLSize(width: rgbTexture.width, height: rgbTexture.height, depth: 1)
        computeEncoder.dispatchThreads(threadsPerGrid, threadsPerThreadgroup: threadsPerThreadgroup)
        if PQSRTCDiagnostics.remoteVideoTraceLoggingEnabled, didLogIOSI420Conversion == false {
            didLogIOSI420Conversion = true
            let traceLine = "[MetalProcessor] iOS I420->Metal srcSize=\(i420Buffer.width)x\(i420Buffer.height) " +
                "srcStrides(y/u/v)=\(i420Buffer.strideY)/\(i420Buffer.strideU)/\(i420Buffer.strideV) " +
                "dstTextureFormat=\(rgbTexture.pixelFormat.rawValue) dstTextureSize=\(rgbTexture.width)x\(rgbTexture.height)"
            Self.traceLogger.log(
                level: .trace,
                message: Message(stringLiteral: traceLine)
            )
        }
        defer {
            computeEncoder.endEncoding()
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
        }
        return rgbTexture
    }

    func createMetalTexturesFromYUVPlanes(
        yData: UnsafePointer<UInt8>,
        uData: UnsafePointer<UInt8>,
        vData: UnsafePointer<UInt8>,
        yStride: Int,
        uStride: Int,
        vStride: Int,
        width: Int,
        height: Int,
        device: MTLDevice
    ) throws -> I420Textures {

        let chromaWidth = (width + 1) / 2
        let chromaHeight = (height + 1) / 2
        let bytesPerRowY = max(1, yStride)
        let bytesPerRowU = max(1, uStride)
        let bytesPerRowV = max(1, vStride)

        if PQSRTCDiagnostics.remoteVideoTraceLoggingEnabled, i420PlaneUploadLogCount < 10 {
            i420PlaneUploadLogCount += 1
            let rowSampleY = describePlaneRows(ptr: yData, stride: bytesPerRowY, rowCount: height, logicalWidth: width)
            let rowSampleU = describePlaneRows(ptr: uData, stride: bytesPerRowU, rowCount: chromaHeight, logicalWidth: chromaWidth)
            let rowSampleV = describePlaneRows(ptr: vData, stride: bytesPerRowV, rowCount: chromaHeight, logicalWidth: chromaWidth)
            let traceLine = "[MetalProcessor] I420 upload #\(i420PlaneUploadLogCount) " +
                "size=\(width)x\(height) chroma=\(chromaWidth)x\(chromaHeight) " +
                "strides(y/u/v)=\(yStride)/\(uStride)/\(vStride) " +
                "expected(y/u/v)=\(width)/\(chromaWidth)/\(chromaWidth) " +
                "rowSampleY=\(rowSampleY) rowSampleU=\(rowSampleU) rowSampleV=\(rowSampleV)"
            Self.traceLogger.log(
                level: .trace,
                message: Message(stringLiteral: traceLine)
            )
        }

        // Create Metal texture for Y component (luminance)
        let textureDescriptorY = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: width, height: height, mipmapped: false)
        textureDescriptorY.usage = [.shaderRead, .shaderWrite]

        guard let yTexture = device.makeTexture(descriptor: textureDescriptorY) else {
            throw MetalScalingErrors.failedToCreateTextureCache
        }

        let regionY = MTLRegionMake2D(0, 0, width, height)
        yTexture.replace(region: regionY, mipmapLevel: 0, withBytes: yData, bytesPerRow: bytesPerRowY)

        // Create Metal texture for U component (chrominance)
        let textureDescriptorU = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: chromaWidth, height: chromaHeight, mipmapped: false)
        textureDescriptorU.usage = [.shaderRead, .shaderWrite]

        guard let uTexture = device.makeTexture(descriptor: textureDescriptorU) else {
            throw MetalScalingErrors.failedToCreateTextureCache
        }

        let regionU = MTLRegionMake2D(0, 0, chromaWidth, chromaHeight)
        uTexture.replace(region: regionU, mipmapLevel: 0, withBytes: uData, bytesPerRow: bytesPerRowU)

        // Create Metal texture for V component (chrominance)
        let textureDescriptorV = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: chromaWidth, height: chromaHeight, mipmapped: false)
        textureDescriptorV.usage = [.shaderRead, .shaderWrite]

        guard let vTexture = device.makeTexture(descriptor: textureDescriptorV) else {
            throw MetalScalingErrors.failedToCreateTextureCache
        }

        let regionV = MTLRegionMake2D(0, 0, chromaWidth, chromaHeight)
        vTexture.replace(region: regionV, mipmapLevel: 0, withBytes: vData, bytesPerRow: bytesPerRowV)

        return I420Textures(
            yTexture: yTexture,
            uTexture: uTexture,
            vTexture: vTexture)
    }

    private func describePlaneRows(
        ptr: UnsafePointer<UInt8>,
        stride: Int,
        rowCount: Int,
        logicalWidth: Int
    ) -> String {
        guard rowCount > 0, stride > 0, logicalWidth > 0 else { return "none" }
        let rows = [0, rowCount / 2, max(0, rowCount - 1)]
        var out: [String] = []
        out.reserveCapacity(rows.count)
        for row in rows {
            let rowPtr = ptr.advanced(by: row * stride)
            let previewCount = min(8, logicalWidth)
            let preview = previewRowBytes(rowPtr, count: previewCount)
            let stats = sampleStats(rowPtr, count: min(logicalWidth, 64))
            out.append("r\(row):\(preview) s=\(stats.min)/\(stats.max)/\(stats.avg)")
        }
        return out.joined(separator: " | ")
    }

    private func previewRowBytes(_ ptr: UnsafePointer<UInt8>, count: Int) -> String {
        guard count > 0 else { return "[]" }
        var values: [String] = []
        values.reserveCapacity(count)
        for i in 0..<count {
            values.append(String(format: "%02x", ptr[i]))
        }
        return "[" + values.joined(separator: " ") + "]"
    }

    private func sampleStats(_ ptr: UnsafePointer<UInt8>, count: Int) -> (min: Int, max: Int, avg: Int) {
        guard count > 0 else { return (0, 0, 0) }
        var lo = Int.max
        var hi = Int.min
        var sum = 0
        for i in 0..<count {
            let value = Int(ptr[i])
            lo = min(lo, value)
            hi = max(hi, value)
            sum += value
        }
        return (lo, hi, sum / count)
    }
}
#endif
