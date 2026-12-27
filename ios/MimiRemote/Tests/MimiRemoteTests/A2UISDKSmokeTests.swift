import A2UICore
import A2UISwiftUI
import BasicCatalog
import OrderedJSON
import SwiftUI
import XCTest

/// 验证官方 Google A2UI Swift SDK（v0.14.0+swift）在严格模式下的基础链接、
/// v1.0 `createSurface` 解析、`@path` 双向写入 `dataModel` 以及非法 schema/未知组件拦截。
@MainActor
final class A2UISDKSmokeTests: XCTestCase {
    func testStrictMessageProcessorParsesV10CreateSurfaceWithWritablePathBinding() throws {
        let processor = MessageProcessor(
            catalog: V10BasicCatalog.catalog,
            validationConfig: .strict
        )

        let payload = try JSONValue.parse("""
        {
          "version": "1.0",
          "createSurface": {
            "surfaceId": "smoke-surface",
            "catalogId": "\(V10BasicCatalog.catalogURI)",
            "sendDataModel": true,
            "components": [
              {
                "id": "root",
                "component": "Column",
                "children": ["heading", "titleInput"]
              },
              {
                "id": "heading",
                "component": "Text",
                "text": "Interactive controls",
                "variant": "body"
              },
              {
                "id": "titleInput",
                "component": "TextField",
                "label": "Title",
                "value": { "@path": "/form/title" }
              }
            ],
            "dataModel": {
              "form": {
                "title": "Initial title"
              }
            }
          }
        }
        """)

        try processor.processMessages(payload)

        let surface = try XCTUnwrap(processor.surfaceGroupModel["smoke-surface"])
        XCTAssertEqual(surface.protocolVersion, .v10)
        XCTAssertEqual(surface.dataModel.get("/form/title"), .string("Initial title"))

        let rootNode = try XCTUnwrap(surface.rootNode)
        XCTAssertEqual(rootNode.type, "Column")
        XCTAssertEqual(rootNode.allChildNodes.map(\.id), ["heading", "titleInput"])

        let inputNode = try XCTUnwrap(rootNode.allChildNodes.first { $0.id == "titleInput" })
        let titleBinding = try XCTUnwrap(inputNode.properties["value"] as? DataBinding<String>)
        XCTAssertEqual(titleBinding.identity, .path("/form/title"))
        XCTAssertEqual(titleBinding.value, "Initial title")

        // 通过 A2UICore 解析出的可写 `@path` 绑定回写数据模型，验证响应式状态链路。
        titleBinding.set("Updated title")
        XCTAssertEqual(surface.dataModel.get("/form/title"), .string("Updated title"))

        let exportedModel = try XCTUnwrap(processor.getRendererDataModel(surfaceID: "smoke-surface"))
        XCTAssertEqual(exportedModel["form"]?["title"], .string("Updated title"))

        // 验证仅链接 A2UISwiftCore + A2UISwiftUI + BasicCatalog（不链接 BasicCatalogSwiftUI）即可构造 Surface。
        let textImplementation = ComponentImplementation(api: V10BasicCatalogComponents.text) { node in
            Text(node.string(for: "text") ?? "")
        }
        let customCatalog = Catalog(
            id: V10BasicCatalog.catalogURI,
            protocolVersion: .v10,
            components: [textImplementation],
            functions: V10BasicFunctions.allFunctions
        )
        let swiftUISurface = Surface(viewModel: surface, catalog: customCatalog)
        XCTAssertEqual(swiftUISurface.surfaceID, "smoke-surface")
        XCTAssertEqual(swiftUISurface.defaultCatalogID, V10BasicCatalog.catalogURI)
    }

    func testStrictMessageProcessorRejectsInvalidH2TextVariant() throws {
        let processor = MessageProcessor(
            catalog: V10BasicCatalog.catalog,
            validationConfig: .strict
        )

        // A2UI v1.0 BasicCatalog 的 Text.variant 仅允许 caption/body，不再允许 v0.9 的 h2。
        let invalidVariantPayload = try JSONValue.parse("""
        {
          "version": "1.0",
          "createSurface": {
            "surfaceId": "invalid-h2-surface",
            "catalogId": "\(V10BasicCatalog.catalogURI)",
            "components": [
              {
                "id": "root",
                "component": "Text",
                "text": "Legacy heading",
                "variant": "h2"
              }
            ]
          }
        }
        """)

        XCTAssertThrowsError(try processor.processMessages(invalidVariantPayload))
        XCTAssertNil(processor.surfaceGroupModel["invalid-h2-surface"])
    }

    func testStrictMessageProcessorRejectsUnknownComponent() throws {
        let processor = MessageProcessor(
            catalog: V10BasicCatalog.catalog,
            validationConfig: .strict
        )

        let unknownComponentPayload = try JSONValue.parse("""
        {
          "version": "1.0",
          "createSurface": {
            "surfaceId": "unknown-component-surface",
            "catalogId": "\(V10BasicCatalog.catalogURI)",
            "components": [
              {
                "id": "root",
                "component": "MimiUnknownWidget"
              }
            ]
          }
        }
        """)

        XCTAssertThrowsError(try processor.processMessages(unknownComponentPayload))
        XCTAssertNil(processor.surfaceGroupModel["unknown-component-surface"])
    }
}
