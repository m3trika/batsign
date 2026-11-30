//
//  LocalInstallPreflight.swift
//  Feather
//
//  Checks the local install server the way installd will reach it, before the
//  itms-services link is opened.
//
//  installd fails silently: a blocked DNS name, an untrusted certificate and a
//  server that is not answering all look the same on screen, an install that
//  sits on "Ready". This makes one HTTPS request to the server's own /ping
//  route first and says which of those it is.
//

import Foundation
import Darwin
import OSLog

enum LocalInstallPreflight {
	enum Failure: LocalizedError {
		/// The host name does not resolve at all.
		case dnsFailed(host: String)
		/// The host name resolves, but not to this device.
		case dnsNotLoopback(host: String, addresses: [String])
		/// TLS failed: the certificate is not trusted, expired or wrong.
		case tlsFailed(String)
		/// Nothing answered on the port.
		case connectionFailed(String)
		/// Something else; not certain to break the install.
		case other(String)

		/// Whether the install is certain to fail. `other` is not, so the user
		/// may still try.
		var isDefinite: Bool {
			if case .other = self { return false }
			return true
		}

		var errorDescription: String? {
			switch self {
			case .dnsFailed(let host):
				return "\(host) does not resolve on this network, so iOS cannot reach the local installer. Your DNS is blocking it (iCloud Private Relay, a VPN, or an ad-blocking or rebind-protecting DNS). Allowlist backloop.dev or turn that off, then try again."
			case .dnsNotLoopback(let host, let addresses):
				return "\(host) resolves to \(addresses.joined(separator: ", ")) instead of this device (127.0.0.1 or ::1). Your DNS is rewriting it. Allowlist backloop.dev or turn off DNS filtering, then try again."
			case .tlsFailed(let reason):
				return "iOS does not accept the local installer's certificate (\(reason)). Check Settings › Installation › Server & SSL › Test Trust, and make sure \"BatSign Local Installer CA\" is on in Settings › General › About › Certificate Trust Settings."
			case .connectionFailed(let reason):
				return "The local installer did not answer (\(reason)). Close this screen and try again."
			case .other(let reason):
				return "The local installer could not be checked (\(reason))."
			}
		}
	}

	/// Resolves the host, then requests `url` (the server's /ping route).
	/// Returns nil when the server answered over trusted HTTPS.
	static func check(_ url: URL, timeout: TimeInterval = 6) async -> Failure? {
		guard let host = url.host, !host.isEmpty else {
			return .other("the install URL has no host")
		}

		if !_isIPLiteral(host) {
			let addresses = await Task.detached(priority: .userInitiated) {
				LocalInstallPreflight._resolve(host)
			}.value
			if addresses.isEmpty {
				Logger.misc.error("preflight: \(host, privacy: .public) did not resolve")
				return .dnsFailed(host: host)
			}
			if !addresses.contains(where: { LocalInstallPreflight._isLoopback($0) }) {
				Logger.misc.error("preflight: \(host, privacy: .public) resolves to \(addresses.joined(separator: ","), privacy: .public)")
				return .dnsNotLoopback(host: host, addresses: addresses)
			}
		}

		let configuration = URLSessionConfiguration.ephemeral
		configuration.timeoutIntervalForRequest = timeout
		configuration.timeoutIntervalForResource = timeout
		configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
		configuration.connectionProxyDictionary = [:]
		let session = URLSession(configuration: configuration)
		defer { session.finishTasksAndInvalidate() }

		do {
			let (_, response) = try await session.data(from: url)
			guard let http = response as? HTTPURLResponse else {
				return .other("no HTTP response")
			}
			guard http.statusCode == 200 else {
				return .other("the server answered \(http.statusCode)")
			}
			Logger.misc.info("preflight: \(url.absoluteString, privacy: .public) OK")
			return nil
		} catch let error as URLError {
			Logger.misc.error("preflight: \(url.absoluteString, privacy: .public) failed: \(error.code.rawValue) \(error.localizedDescription, privacy: .public)")
			switch error.code {
			case .cannotFindHost, .dnsLookupFailed:
				return .dnsFailed(host: host)
			case .serverCertificateUntrusted,
				.serverCertificateHasBadDate,
				.serverCertificateHasUnknownRoot,
				.serverCertificateNotYetValid,
				.clientCertificateRejected,
				.secureConnectionFailed,
				.appTransportSecurityRequiresSecureConnection:
				return .tlsFailed(error.localizedDescription)
			case .cannotConnectToHost, .timedOut, .networkConnectionLost, .notConnectedToInternet:
				return .connectionFailed(error.localizedDescription)
			default:
				return .other(error.localizedDescription)
			}
		} catch {
			return .other(error.localizedDescription)
		}
	}

	// MARK: Resolution

	private static func _resolve(_ host: String) -> [String] {
		var hints = addrinfo()
		hints.ai_family = AF_UNSPEC
		hints.ai_socktype = SOCK_STREAM
		var result: UnsafeMutablePointer<addrinfo>?
		guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else {
			return []
		}
		defer { freeaddrinfo(first) }

		var addresses: [String] = []
		var current: UnsafeMutablePointer<addrinfo>? = first
		while let info = current {
			if let address = info.pointee.ai_addr {
				var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
				if getnameinfo(address, info.pointee.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
					let string = String(cString: buffer)
					if !addresses.contains(string) {
						addresses.append(string)
					}
				}
			}
			current = info.pointee.ai_next
		}
		return addresses
	}

	private static func _isLoopback(_ address: String) -> Bool {
		address == "::1" || address.hasPrefix("127.")
	}

	private static func _isIPLiteral(_ host: String) -> Bool {
		var v4 = in_addr()
		var v6 = in6_addr()
		return inet_pton(AF_INET, host, &v4) == 1 || inet_pton(AF_INET6, host, &v6) == 1
	}
}
