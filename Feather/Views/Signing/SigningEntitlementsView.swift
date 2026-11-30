//
//  SigningEntitlementsView.swift
//  Feather
//
//  Created by samara on 20.04.2025.
//

import SwiftUI
import NimbleViews

// MARK: - View
struct SigningEntitlementsView: View {
	@State private var _isAddingPresenting = false
	@State private var _custom: [String: Any]?
	@State private var _readError: String?

	@Binding var bindingValue: URL?
	/// The provisioning profile of the certificate selected for this signing,
	/// used to show which keys are pinned and which the profile does not grant.
	var provisionPath: String?

	// MARK: Body
	var body: some View {
		NBList(.localized("Entitlements")) {
			Section {
				if let ent = bindingValue {
					Text(ent.lastPathComponent)
						.swipeActions() {
							Button(.localized("Delete")) {
								FileManager.default.deleteStored(ent) { _ in
									bindingValue = nil
								}
							}
						}
					Button(.localized("Remove custom entitlements"), role: .destructive) {
						FileManager.default.deleteStored(ent) { _ in
							bindingValue = nil
						}
					}
				} else {
					Button(.localized("Select entitlements file")) {
						_isAddingPresenting = true
					}
				}
			} footer: {
				Text("A custom .plist or .entitlements file replaces the entitlements from the provisioning profile. application-identifier, team-identifier and get-task-allow are always taken from the profile, and keychain groups are moved to its team, so the app stays installable.")
			}

			if let _readError {
				Section {
					Text(_readError)
						.foregroundStyle(.red)
				}
			}

			if let custom = _custom {
				let notGranted = _notGranted(custom)
				if !notGranted.isEmpty {
					Section {
						ForEach(notGranted, id: \.self) { key in
							Text(key)
								.font(.footnote.monospaced())
						}
					} header: {
						Text("Not in the profile")
					} footer: {
						Text("The selected certificate's profile does not grant these. iOS will most likely refuse to install the app while they are present.")
					}
				}

				Section {
					ForEach(custom.keys.sorted(), id: \.self) { key in
						VStack(alignment: .leading, spacing: 2) {
							Text(key)
								.font(.footnote.monospaced())
							Text(EntitlementsReplacer.identityKeys.contains(key) ? "Pinned to the profile" : _describe(custom[key]))
								.font(.caption)
								.foregroundStyle(.secondary)
								.lineLimit(3)
						}
					}
				} header: {
					Text("\(custom.count) entitlements")
				}
			}
		}
		.onAppear(perform: _load)
		.onChange(of: bindingValue) { _ in _load() }
		.sheet(isPresented: $_isAddingPresenting) {
			FileImporterRepresentableView(
				allowedContentTypes: [.xmlPropertyList, .plist, .entitlements],
				onDocumentsPicked: { urls in
					guard let selectedFileURL = urls.first else { return }

					// Checked before it is stored: a file that is not a plist
					// dictionary would only fail later, at signing.
					let scoped = selectedFileURL.startAccessingSecurityScopedResource()
					defer { if scoped { selectedFileURL.stopAccessingSecurityScopedResource() } }
					do {
						_ = try EntitlementsReplacer.readCustom(at: selectedFileURL)
					} catch {
						_readError = error.localizedDescription
						return
					}

					FileManager.default.moveAndStore(selectedFileURL, with: "FeatherEntitlement") { url in
						bindingValue = url
					}
				}
			)
			.ignoresSafeArea()
		}
	}

	private func _load() {
		guard let url = bindingValue else {
			_custom = nil
			return
		}
		do {
			_custom = try EntitlementsReplacer.readCustom(at: url)
			_readError = nil
		} catch {
			_custom = nil
			_readError = error.localizedDescription
		}
	}

	private func _notGranted(_ custom: [String: Any]) -> [String] {
		guard
			let provisionPath,
			let profile = EntitlementsReplacer.profileEntitlements(provisionPath: provisionPath)
		else {
			return []
		}
		return EntitlementsReplacer.keysNotInProfile(custom: custom, profile: profile)
	}

	private func _describe(_ value: Any?) -> String {
		switch value {
		case let bool as Bool: return bool ? "true" : "false"
		case let string as String: return string
		case let array as [Any]: return array.map { "\($0)" }.joined(separator: ", ")
		case let number as NSNumber: return number.stringValue
		case .some(let other): return "\(other)"
		case .none: return ""
		}
	}
}
