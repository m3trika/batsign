//
//  EntitlementsReplacer.swift
//  Feather
//
//  Replaces an app's entitlements with a custom .plist / .entitlements file.
//
//  zsign embeds whatever file it is given byte for byte, instead of the
//  provisioning profile's entitlements, in every executable it signs. Handing it
//  the user's file as picked had three ways to produce an app iOS will not
//  install:
//
//  - a binary plist (what Xcode and most tools save) was embedded as binary,
//    and the signature blob must be XML;
//  - `application-identifier`, `com.apple.developer.team-identifier` and
//    `get-task-allow` copied from someone else's app named another team, and
//    installd refuses a signature whose identity does not match the profile;
//  - `keychain-access-groups` kept the other team's prefix.
//
//  This keeps the file's entitlements but pins those identity values to the
//  signing profile, and writes the result as an XML plist for zsign.
//

import Foundation
import OSLog

enum EntitlementsReplacer {
	/// Keys whose value must come from the provisioning profile, never from the
	/// custom file, or the signature names a different identity than the profile.
	static let identityKeys = [
		"application-identifier",
		"com.apple.developer.team-identifier",
		"get-task-allow",
	]

	enum ReplaceError: LocalizedError {
		case unreadable(String)
		case notADictionary
		case writeFailed(String)

		var errorDescription: String? {
			switch self {
			case .unreadable(let reason):
				"The custom entitlements file could not be read as a property list: \(reason)"
			case .notADictionary:
				"The custom entitlements file must be a property list whose root is a dictionary."
			case .writeFailed(let reason):
				"The custom entitlements could not be prepared for signing: \(reason)"
			}
		}
	}

	/// Reads a custom entitlements file. XML, binary and `.entitlements` files
	/// are all accepted.
	static func readCustom(at url: URL) throws -> [String: Any] {
		let data: Data
		do {
			data = try Data(contentsOf: url)
		} catch {
			throw ReplaceError.unreadable(error.localizedDescription)
		}
		let object: Any
		do {
			object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
		} catch {
			throw ReplaceError.unreadable(error.localizedDescription)
		}
		guard let dictionary = object as? [String: Any] else {
			throw ReplaceError.notADictionary
		}
		return dictionary
	}

	/// The entitlements inside a .mobileprovision (a CMS envelope around an
	/// XML plist), or nil when the profile cannot be read.
	static func profileEntitlements(provisionPath: String) -> [String: Any]? {
		guard
			!provisionPath.isEmpty,
			let data = try? Data(contentsOf: URL(fileURLWithPath: provisionPath)),
			let start = data.range(of: Data("<?xml".utf8)),
			let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex)
		else {
			return nil
		}
		let plistData = data.subdata(in: start.lowerBound..<end.upperBound)
		guard
			let profile = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any]
		else {
			return nil
		}
		return profile["Entitlements"] as? [String: Any]
	}

	/// The custom entitlements with the identity keys taken from the profile.
	///
	/// - Identity keys (`identityKeys`) are copied from the profile when it has
	///   them, and removed when it does not, so they always agree with it.
	/// - `keychain-access-groups` entries that start with another team's prefix
	///   are moved under the profile's team.
	static func merged(custom: [String: Any], profile: [String: Any]?) -> [String: Any] {
		var result = custom
		guard let profile else { return result }

		for key in identityKeys {
			result[key] = profile[key]
		}

		if
			let teamID = profile["com.apple.developer.team-identifier"] as? String,
			!teamID.isEmpty,
			let groups = result["keychain-access-groups"] as? [String]
		{
			result["keychain-access-groups"] = groups.map { group in
				rewriteTeamPrefix(of: group, to: teamID)
			}
		}

		return result
	}

	/// Custom keys the profile does not grant. iOS usually refuses to install an
	/// app that claims an entitlement its profile lacks, so these are worth
	/// showing before signing. Identity keys are excluded: they are pinned.
	static func keysNotInProfile(custom: [String: Any], profile: [String: Any]) -> [String] {
		custom.keys
			.filter { !identityKeys.contains($0) && profile[$0] == nil }
			.sorted()
	}

	/// Prepares the file zsign signs with: the merged entitlements as an XML
	/// plist in `directory`. Returns its path.
	static func prepare(customFile: URL, provisionPath: String, in directory: URL) throws -> URL {
		let custom = try readCustom(at: customFile)
		let profile = profileEntitlements(provisionPath: provisionPath)
		if profile == nil {
			Logger.signing.warning("Custom entitlements: the provisioning profile could not be read, identity keys are left as in the file")
		}
		let entitlements = merged(custom: custom, profile: profile)

		if let profile {
			let extra = keysNotInProfile(custom: custom, profile: profile)
			if !extra.isEmpty {
				Logger.signing.warning("Custom entitlements not granted by the profile: \(extra.joined(separator: ", "), privacy: .public)")
			}
		}

		do {
			let data = try PropertyListSerialization.data(fromPropertyList: entitlements, format: .xml, options: 0)
			try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
			let url = directory.appendingPathComponent("BatSignEntitlements-\(UUID().uuidString).plist")
			try data.write(to: url, options: .atomic)
			Logger.signing.info("Custom entitlements replace the profile's (\(entitlements.count) keys)")
			return url
		} catch {
			throw ReplaceError.writeFailed(error.localizedDescription)
		}
	}

	/// `ABCDE12345.com.example.shared` → `<teamID>.com.example.shared`.
	/// Groups without a 10-character team prefix are left alone.
	private static func rewriteTeamPrefix(of group: String, to teamID: String) -> String {
		guard let dot = group.firstIndex(of: ".") else { return group }
		let prefix = group[..<dot]
		let looksLikeTeam = prefix.count == 10 && prefix.allSatisfy { $0.isASCII && ($0.isUppercase || $0.isNumber) }
		guard looksLikeTeam, prefix != teamID else { return group }
		return teamID + String(group[dot...])
	}
}
