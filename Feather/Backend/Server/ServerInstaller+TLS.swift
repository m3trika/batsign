//
//  Server+TLS.swift
//  feather
//
//  Created by samara on 22.08.2024.
//  Copyright © 2024 Lakr Aream. All Rights Reserved.
//  ORIGINALLY LICENSED UNDER GPL-3.0, MODIFIED FOR USE FOR FEATHER
//

import Foundation
import NIOSSL
import NIOTLS
import Vapor
import SystemConfiguration.CaptiveNetwork

// MARK: - Class extension: TLS/Setup
extension ServerInstaller {
	/// Coordinates readers with the three-file certificate replacement so a
	/// server can never load a new key with an old certificate (or vice
	/// versa). Ported with the certificate fixes.
	private static let tlsIdentityLock = NSLock()

	/// Runs an operation while the TLS identity on disk cannot be replaced.
	static func withTLSIdentityLock<T>(_ operation: () throws -> T) rethrows -> T {
		tlsIdentityLock.lock()
		defer { tlsIdentityLock.unlock() }
		return try operation()
	}

	private static func makeTLSConfiguration(
		certificateURL: URL,
		privateKeyURL: URL
	) throws -> TLSConfiguration {
		try TLSConfiguration.makeServerConfiguration(
			certificateChain: NIOSSLCertificate.fromPEMFile(certificateURL.path).map {
				NIOSSLCertificateSource.certificate($0)
			},
			privateKey: .privateKey(
				try NIOSSLPrivateKey(file: privateKeyURL.path, format: .pem)
			)
		)
	}

	// MARK: Setup
	static let env: Environment = {
		var env = (try? Environment.detect()) ?? .development
		try? LoggingSystem.bootstrap(from: &env)
		return env
	}()
	
	func setupApp(port: Int) throws -> Application {
		let app = Application(Self.env)
		app.threadPool = .init(numberOfThreads: 1)

		// Both server methods serve TLS when a certificate is configured and
		// usable. installd refuses an itms-services manifest over plain HTTP, so
		// Semi Local, which used to serve HTTP on the LAN address, could never
		// install anything; it now differs from Fully Local only in how the link
		// is opened (an in-app Safari page). The OTA manifest's URLs must match
		// this choice.
		if Self.hasCertificateMaterial(), let tls = try tls() {
			app.http.server.configuration.tlsConfiguration = tls
			usesTLS = true
		}

		app.http.server.configuration.hostname = sni()
		app.http.server.configuration.tcpNoDelay = true
		// `::` accepts IPv6 and, on Darwin (IPV6_V6ONLY off by default), IPv4
		// too, so the certificate's name works whether it resolves to
		// 127.0.0.1 or ::1. `ServerInstaller.init` falls back to 127.0.0.1 if the
		// bind fails. Requests from anything but loopback are refused in
		// `_configureRoutes`.
		app.http.server.configuration.address = .hostname("::", port: port)
		app.http.server.configuration.port = port
		app.routes.defaultMaxBodySize = "128mb"
		app.routes.caseInsensitive = false
		return app
	}


	// MARK: Files/IP
	func sni() -> String {
		let localhost = "127.0.0.1"

		// The certificate's name for both server methods: it is the only host
		// the TLS identity is valid for. (Semi Local used to pick the LAN or
		// cellular address here, which no certificate covers.)
		//
		// An empty file is not a host name. Both of these used to be returned as
		// they came, and an empty host is a URL that cannot be built.
		if let name = readCommonName(), !name.isEmpty {
			return name
		}
		
		return localhost
	}

	/// Whether a server certificate and its name are there to be used.
	static func hasCertificateMaterial() -> Bool {
		guard
			Self.getUrl("server", ext: "crt") != nil,
			Self.getUrl("server", ext: "pem") != nil,
			let name = Self.getUrl("commonName", ext: "txt"),
			let contents = try? String(contentsOf: name, encoding: .utf8)
		else {
			return false
		}
		
		return !contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
	}

	private static func isUsableTLSHost(_ host: String) -> Bool {
		guard
			!host.isEmpty,
			host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
			let components = URLComponents(string: "https://\(host)"),
			components.host == host,
			components.url != nil
		else {
			return false
		}
		return true
	}
	
	func tls() throws -> TLSConfiguration? {
		return try Self.withTLSIdentityLock {
			guard
				let crt = Self.getUrl("server", ext: "crt"),
				let pem = Self.getUrl("server", ext: "pem")
			else {
				return nil
			}

			return try Self.makeTLSConfiguration(
				certificateURL: crt,
				privateKeyURL: pem
			)
		}
	}

	func readCommonName() -> String? {
		Self.withTLSIdentityLock {
			guard let url = Self.getUrl("commonName", ext: "txt") else {
				return nil
			}

			guard let value = try? String(contentsOf: url, encoding: .utf8)
				.trimmingCharacters(in: .whitespacesAndNewlines),
				!value.isEmpty
			else {
				return nil
			}

			return value
		}
	}
}

extension ServerInstaller {
	/// The TLS identity files. They only ever come from the app bundle: the
	/// build bundles a leaf issued by the private local CA (see `LocalCA`).
	/// Copies that old versions downloaded into Documents (the dead public
	/// backloop.dev certificates) are ignored.
	static func getUrl(_ name: String, ext: String) -> URL? {
		Bundle.main.url(forResource: name, withExtension: ext)
	}

}
