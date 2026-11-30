//
//  Server.swift
//  feather
//
//  Created by samara on 22.08.2024.
//  Copyright © 2024 Lakr Aream. All Rights Reserved.
//  ORIGINALLY LICENSED UNDER GPL-3.0, MODIFIED FOR USE FOR FEATHER
//

import Foundation
import Vapor
import NIOSSL
import NIOTLS
import SwiftUI
import IDeviceSwift
import OSLog

// MARK: - Class
class ServerInstaller: Identifiable, ObservableObject {
	let id = UUID()
	let port = Int.random(in: 4000...8000)
	private var _needsShutdown = false
	
	var packageUrl: URL?
	var app: AppInfoPresentable
	@ObservedObject var viewModel: InstallerStatusViewModel
	private var _server: Application?

	/// Why the local server is not answering, if it is not.
	///
	/// The initialiser used to `throw`, and the one place that built one did it
	/// inside a `try!` in a view's initialiser: a port that was still held by the
	/// previous install took the whole app down as the sheet opened. Binding now
	/// fails into this, and the sheet can say what happened instead.
	private(set) var startupError: Error?

	/// Whether the server came up with TLS. The install URLs are built to match,
	/// so this is not cosmetic: see `setupApp`, which is where it is set.
	var usesTLS = false

	init(app: AppInfoPresentable, viewModel: InstallerStatusViewModel) {
		self.app = app
		self.viewModel = viewModel
		_setup()

		// iOS only installs from an HTTPS manifest. A server that came up
		// without TLS would hand installd a link it silently ignores, so it is
		// refused here with a reason instead.
		if _server != nil, !usesTLS {
			startupError = PlainHTTPError()
			_server?.shutdown()
			_server = nil
		}

		// With the private CA (either server method): if the phone does not
		// trust the CA yet, installd would refuse the manifest without telling
		// anyone and the install would sit on "Ready" for ever. Refuse here
		// instead, with the steps to fix it.
		if _server != nil, usesTLS, LocalCA.isBundled {
			if case .notTrusted(let reason) = LocalCA.evaluateSystemTrust() {
				startupError = LocalCA.NotTrustedError(reason: reason)
				_server?.shutdown()
				_server = nil
			}
		}

		_configureRoutes()

		do {
			try _server?.server.start()
			_needsShutdown = _server != nil
		} catch {
			// The server listens on `::` so that both 127.0.0.1 and ::1 reach
			// it. Should IPv6 be unavailable, IPv4 alone is what it used to be.
			if let server = _server {
				Logger.misc.warning("install server: dual-stack bind failed (\(error.localizedDescription, privacy: .public)), retrying on IPv4")
				server.http.server.configuration.address = .hostname("127.0.0.1", port: port)
				do {
					try server.server.start()
					_needsShutdown = true
				} catch {
					self.startupError = error
					_server = nil
				}
			} else {
				self.startupError = error
				_server = nil
			}
		}
	}

	/// Whether the local install server came up. The other two install routes
	/// (`idevice`) does not need it.
	var isAvailable: Bool { _server != nil }

	/// Stop serving the staged package once install has failed or timed out.
	/// Idempotent because view teardown and failure recovery can race.
	func stop() {
		_shutdownServer()
		_server = nil
		packageUrl = nil
	}
	
	deinit {
		_shutdownServer()
	}
	
	private func _setup() {
		do {
			self._server = try setupApp(port: port)
		} catch {
			// A TLS identity that is revoked or unusable is refused by
			// `setupApp` — recorded here so the install screen can say why
			// instead of sitting on a server that never came up.
			self.startupError = error
			self._server = nil
		}
	}
		
	private func _configureRoutes() {
		_server?.get("*") { [weak self] req in
			guard let self else { return Response(status: .badGateway) }
			// Only this device installs from this server. It listens on `::`
			// so both 127.0.0.1 and ::1 work, which also makes it reachable
			// from the local network: anything not from loopback is refused.
			guard Self.isLoopback(req.remoteAddress?.ipAddress) else {
				return Response(status: .forbidden)
			}
			switch req.url.path {
			case plistEndpoint.path:
				self._updateStatus(.sendingManifest)
				return Response(status: .ok, version: req.version, headers: [
					"Content-Type": "text/xml",
				], body: .init(data: installManifestData))
			case displayImageSmallEndpoint.path:
				return Response(status: .ok, version: req.version, headers: [
					"Content-Type": "image/png",
				], body: .init(data: displayImageSmallData))
			case displayImageLargeEndpoint.path:
				return Response(status: .ok, version: req.version, headers: [
					"Content-Type": "image/png",
				], body: .init(data: displayImageLargeData))
			case payloadEndpoint.path:
				guard let packageUrl = packageUrl else {
					return Response(status: .notFound)
				}
				
				self._updateStatus(.sendingPayload)
				
				return req.fileio.streamFile(
					at: packageUrl.path
				) { result in
					switch result {
					case .success:
						self._updateStatus(.installing)
					case .failure(let error):
						self._updateStatus(.broken(error))
					}

				}
			case pingEndpoint.path:
				// For `LocalInstallPreflight`; changes no install status.
				return Response(status: .ok, body: .init(string: "ok"))
			case "/install":
				var headers = HTTPHeaders()
				headers.add(name: .contentType, value: "text/html")
				return Response(status: .ok, headers: headers, body: .init(string: self.html))
			default:
				return Response(status: .notFound)
			}
		}
	}
	
	private func _shutdownServer() {
		guard _needsShutdown else { return }
		
		_needsShutdown = false
		_server?.server.shutdown()
		_server?.shutdown()
	}
	
	private func _updateStatus(_ newStatus: InstallerStatusViewModel.InstallerStatus) {
		DispatchQueue.main.async {
			self.viewModel.status = newStatus
		}
	}
		
	/// 127.0.0.0/8, ::1, or an IPv4-mapped 127.x address.
	static func isLoopback(_ address: String?) -> Bool {
		guard let address else { return false }
		let lowered = address.lowercased()
		return lowered == "::1"
			|| lowered.hasPrefix("127.")
			|| lowered.hasPrefix("::ffff:127.")
	}

	func getServerMethod() -> Int {
		UserDefaults.standard.integer(forKey: "Feather.serverMethod")
	}
	
}

/// The local server has no usable HTTPS certificate. iOS will not install
/// from a plain-HTTP manifest, so starting the server would only hang.
struct PlainHTTPError: LocalizedError {
	var errorDescription: String? {
		"The local install server has no usable HTTPS certificate, and iOS only installs from HTTPS. "
			+ "Use a build that bundles the local CA (Settings › Installation › Server & SSL), "
			+ "or the pairing file and tunnel install method."
	}
}
