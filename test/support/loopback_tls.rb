# frozen_string_literal: true

require "openssl"
require "securerandom"
require "socket"

# A real HTTPS server on 127.0.0.1 for tests of the code that opens sockets.
# The handler gets each request and returns [status, headers, body], or
# :drop to close without an answer, or [:truncate, body] to promise the whole
# body and send half. `trust` adds its certificate to this test process's
# default store, so the client under test verifies it as it would any other.
class LoopbackTls
  Request = Struct.new(:method, :target, :headers, :body, :raw_headers)

  attr_reader :port, :requests, :certificate

  # The key exists only in this process and the certificate lapses in an hour.
  def trust
    OpenSSL::SSL::SSLContext::DEFAULT_CERT_STORE.add_file(certificate)
    self
  end

  def initialize(dir, port: 0, &handler)
    @handler = handler
    @requests = Queue.new
    key = OpenSSL::PKey::EC.generate("prime256v1")
    cert = certify(key)
    @certificate = File.join(dir, "loopback.pem").tap { |path| File.write(path, cert.to_pem) }
    @tcp = TCPServer.new("127.0.0.1", port)
    @port = @tcp.addr[1]
    @context = OpenSSL::SSL::SSLContext.new
    @context.cert, @context.key = cert, key
    @thread = Thread.new { loop { Thread.new(@tcp.accept) { |socket| serve(socket) } } }
    @thread.report_on_exception = false
  end

  def url = "https://localhost:#{port}"

  def stop
    @thread.kill
    @tcp.close
  end

  private

  def certify(key)
    cert = OpenSSL::X509::Certificate.new
    # Its own name: OpenSSL finds an issuer by name, and the store may still
    # hold the certificate of an earlier test.
    cert.version, cert.serial = 2, SecureRandom.random_number(2**64)
    cert.subject = cert.issuer = OpenSSL::X509::Name.parse("/CN=loopback #{SecureRandom.hex(8)}")
    cert.public_key = key
    cert.not_before, cert.not_after = Time.now - 60, Time.now + 3600
    names = OpenSSL::X509::ExtensionFactory.new(cert, cert)
    cert.add_extension(names.create_extension("basicConstraints", "CA:TRUE", true))
    cert.add_extension(names.create_extension("subjectAltName", "DNS:localhost"))
    cert.sign(key, "SHA256")
  end

  def serve(tcp)
    socket = OpenSSL::SSL::SSLSocket.new(tcp, @context)
    socket.accept
    request = read(socket) or return
    @requests << request
    answer = @handler.call(request)
    write(socket, *answer) unless answer == :drop
  rescue OpenSSL::SSL::SSLError, SystemCallError, IOError
    nil
  ensure
    tcp.close
  end

  def read(socket)
    method, target, = socket.gets.to_s.split
    return unless method

    raw = []
    while (line = socket.gets&.chomp) && !line.empty?
      raw << line.split(": ", 2)
    end
    headers = raw.to_h { |name, value| [ name.downcase, value ] }
    Request.new(method, target, headers, socket.read(headers["content-length"].to_i).to_s.b, raw)
  end

  def write(socket, status, headers, body = nil)
    status, headers, body, whole = 206, {}, headers.byteslice(0, headers.bytesize / 2), headers.bytesize if status == :truncate
    lines = [ "HTTP/1.1 #{status} X", "Content-Length: #{whole || body.bytesize}", "Connection: close", *headers.map { |name, value| "#{name}: #{value}" } ]
    socket.write("#{lines.join("\r\n")}\r\n\r\n", body)
    socket.flush
  end
end
