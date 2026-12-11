//
//  File.swift
//  SGPurchaseKit
//
//  Created by 王培屹 on 1/1/25.
//

import Foundation
import StoreKit

class SGProductManager {
    @MainActor
    private var items: Set<SGProduct> = []
    @MainActor
    private var plistModels: [PlistModel] = []
    @MainActor
    private var loadTask: Task<Void, Never>? = nil
    private var initTask: Task<Void, Never>? = nil
    @MainActor
    var needReload:Bool{
        return items.filter{$0.product == nil}.count > 0 || items.isEmpty
    }
    func initItems(from url: URL) {
        Logger.log("Initializing purchase items from \(url.lastPathComponent)")
        initTask = Task.detached {
            // Load plist file from url
            guard let data = try? Data(contentsOf: url) else {
                Logger.log("Failed to load purchase plist from \(url.path)")
                assertionFailure("Failed to load plist file from \(url)")
                return
            }
            guard
                let list = try? PropertyListDecoder().decode([String:[PlistModel.PlistItem]].self, from: data)
            else {
                Logger.log("Failed to parse purchase plist at \(url.path)")
                assertionFailure("Failed to parse plist file")
                return
            }
            let model = list.map{key,value in
                PlistModel(groupName:key, items:value)
            }
            await MainActor.run{
                self.plistModels = model
            }
            Logger.log("Initialized purchase groups: \(model.map(\.groupName).sorted().joined(separator: ", "))")
        }
    }
    @MainActor
    func loadItems() async {
        await initTask?.value
        // Deduplicate concurrent metadata loads so overlapping startup or restore
        // checks cannot race on `Product.products(for:)` or overwrite live state.
        if let loadTask {
            await loadTask.value
            return
        }
        guard needReload else {
            return
        }
        let models = plistModels
        let task = Task { @MainActor [weak self] in
            defer { self?.loadTask = nil }
            await self?.performLoadItems(models: models)
        }
        loadTask = task
        await task.value
    }

    @MainActor
    private func performLoadItems(models: [PlistModel]) async {
        // Load products from purchase id
        for model in models {
            let key = model.groupName
            let value = model.stringItems
            let products: [Product]
            Logger.log("Requesting StoreKit product metadata for group \(key), productIDs=\(value.joined(separator: ", "))")
            do {
                products = try await Product.products(for: value)
                Logger.log(
                    "StoreKit product metadata request completed for group \(key), " +
                    "requestedCount=\(value.count), returnedCount=\(products.count), " +
                    "returnedProductIDs=\(products.map(\.id).sorted().joined(separator: ", "))"
                )
            } catch {
                Logger.log(
                    "StoreKit product metadata request failed for group \(key), " +
                    "productIDs=\(value.joined(separator: ", ")): \(Logger.storeKitErrorDescription(error))"
                )
                products = []
            }
            let missingProductIDs = value.filter { productID in
                products.first { $0.id == productID } == nil
            }
            if !missingProductIDs.isEmpty {
                Logger.log("StoreKit product metadata missing for group \(key): \(missingProductIDs.joined(separator: ", "))")
            }
            for productID in value {
                let fetchedProduct = products.first { $0.id == productID }
                // Mutate existing items in place instead of removing and reinserting so
                // live `purchaseInfo` written by a transaction update is never wiped out.
                let product: SGProduct
                if let existing = items.first(where: { $0.productId == productID }) {
                    if let fetchedProduct {
                        existing.product = fetchedProduct
                    }
                    product = existing
                } else {
                    let created = SGProduct(productId: productID, group: key)
                    created.product = fetchedProduct
                    items.insert(created)
                    product = created
                }
                if let storeProduct = product.product {
                    Logger.log(
                        "Group \(key) product metadata loaded for \(productID), " +
                        "isFamilyShareable=\(storeProduct.familySharingLogDescription)"
                    )
                } else {
                    Logger.log("Group \(key) product metadata unavailable for \(productID)")
                }
            }
        }
    }
    @MainActor
    func updateProductStatus(_ transaction: StoreKit.Transaction) async {
        await loadItems()
        let id = transaction.productID
        let item = items.first { $0.productId == id }
        guard let product = item else {
            Logger.log("Received transaction for unknown product id \(id); check PurchaseItems.plist mappings")
            return
        }
        product.purchaseInfo = SGProduct.PurchaseInfo(transaction)
        let familySharingDescription = product.product?.familySharingLogDescription ?? "unknown"
        Logger.log(
            "product: \(product.productId), " +
            "isFamilyShareable=\(familySharingDescription), " +
            "ownershipType=\(transaction.ownershipType.logDescription), " +
            "status: \(String(describing: product.purchaseInfo))"
        )
        
        
    }
    func getProductIDs() async -> [String] {
        await loadItems()
        return await MainActor.run {
            items.map(\.productId)
        }
    }
    
    func getProducts(_ group: String,forDisplayOnly:Bool) async -> [SGProduct] {
        await loadItems()
        let model = await plistModels.first{$0.groupName == group}
        var items = await Array(self.items)
        items = items.filter { $0.group == group && (model?.checkDisplay(of:$0) ?? true || !forDisplayOnly) }
        items.sort{l, r in
            guard let l = l.product, let r = r.product else {
                return l.productId < r.productId
            }
            return l.price < r.price
        }
        return items
    }
    @MainActor
    func checkGroupStatus(_ group: String) async -> Bool{
        let groupItems = await getProducts(group,forDisplayOnly:false)
        let purchasedItems = groupItems.filter {$0.purchaseInfo?.hasPurchased ?? false}
        if !purchasedItems.isEmpty {
            Logger.log("✅group purchased with \(purchasedItems.map(\.productId).joined(separator: " && "))")
            return true
        } else {
            Logger.log("Group \(group) not purchased. \(groupDiagnostics(groupItems))")
            return false
        }
    }
    @MainActor
    func checkGroupPurchaseStatus(_ group: String) async -> SGProduct.PurchaseStatus?{
        let groupItems = await getProducts(group,forDisplayOnly:false)
        let purchases = groupItems.compactMap(\.purchaseInfo).compactMap(\.purchaseStatus)
        if purchases.contains(.lifetime) {
            Logger.log("Group \(group) purchase status resolved as lifetime")
            return .lifetime
        }
        if purchases.contains(.subscription) {
            Logger.log("Group \(group) purchase status resolved as subscription")
            return .subscription
        }
        if purchases.contains(.trail) {
            Logger.log("Group \(group) purchase status resolved as trail")
            return .trail
        }
        Logger.log("Group \(group) purchase status resolved as nil. \(groupDiagnostics(groupItems))")
        return nil
    }
    @MainActor
    func removeCache(){
        items.forEach{$0.removeCache()}
    }

    func waitForInitialization() async {
        await initTask?.value
    }

    @MainActor
    func allGroups() async -> [String] {
        await initTask?.value
        return plistModels.map(\.groupName).sorted()
    }

    @MainActor
    func cachedGroupStatuses() async -> [String: Bool] {
        await initTask?.value
        var statuses: [String: Bool] = [:]
        for model in plistModels {
            let hasPurchased = model.stringItems.contains { productID in
                SGProduct.PurchaseInfo.load(productID)?.hasPurchased == true
            }
            statuses[model.groupName] = hasPurchased
        }
        return statuses
    }
    
    private func groupDiagnostics(_ groupItems: [SGProduct]) -> String {
        if groupItems.isEmpty {
            return "No products found in this group"
        }
        return groupItems.map { product in
            if let purchaseInfo = product.purchaseInfo {
                return "\(product.productId): \(purchaseInfo.decisionLogDescription(policy: SGPurchases.fallbackPolicy))"
            } else {
                return "\(product.productId): no purchase info cached or loaded"
            }
        }.joined(separator: " | ")
    }
}
