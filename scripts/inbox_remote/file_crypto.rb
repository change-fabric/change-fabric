# frozen_string_literal: true

require 'json'
require 'openssl'
require 'securerandom'

module InboxRemote
  # File encryption for the team inbox. X25519, HKDF-SHA256 and AES-256-GCM
  # from OpenSSL only. A random file key encrypts every part and the manifest;
  # it is wrapped once per recipient agent with a fresh ephemeral key pair.
  module FileCrypto
    SPKI = [ '302a300506032b656e032100' ].pack('H*')
    OVERHEAD = 28
    Invalid = Class.new(StandardError)

    module_function

    def generate = OpenSSL::PKey.generate_key('X25519')

    # Raw 32 bytes, read from the DER so it does not depend on newer accessors.
    def public_raw(key) = key.public_to_der.byteslice(-32, 32)

    def public_from(raw)
      raise Invalid, 'a public key is 32 bytes' unless raw.to_s.bytesize == 32

      OpenSSL::PKey.read(SPKI + raw.b)
    end

    def fingerprint(raw) = OpenSSL::Digest::SHA256.hexdigest(raw.b)[0, 32].scan(/.{4}/).join('-')

    def new_file_key = SecureRandom.bytes(32)

    def wrap(file_key, recipient_raw, file_id:, party:)
      eph = generate
      eph_raw = public_raw(eph)
      key = wrap_key(eph.derive(public_from(recipient_raw)), eph_raw, recipient_raw, file_id, party)
      { 'party' => party, 'key' => fingerprint(recipient_raw), 'eph' => b64(eph_raw),
        'box' => b64(seal(key, file_key, "wrap|#{file_id}|#{party}")) }
    end

    def unwrap(wrapped, private_key, file_id:, party:)
      eph_raw = unb64(wrapped['eph'])
      key = wrap_key(private_key.derive(public_from(eph_raw)), eph_raw, public_raw(private_key), file_id, party)
      open(key, unb64(wrapped['box']), "wrap|#{file_id}|#{party}")
    end

    # number counts from 1. parts and size are in the AAD, so a part moved,
    # dropped, repeated or taken from another file does not open.
    def seal_part(file_key, data, file_id:, number:, parts:, size:)
      seal(sub_key(file_key, 'part'), data, "part|#{file_id}|#{number}|#{parts}|#{size}")
    end

    def open_part(file_key, blob, file_id:, number:, parts:, size:)
      open(sub_key(file_key, 'part'), blob, "part|#{file_id}|#{number}|#{parts}|#{size}")
    end

    def seal_manifest(file_key, manifest, file_id:)
      b64(seal(sub_key(file_key, 'manifest'), JSON.generate(manifest), "manifest|#{file_id}"))
    end

    def open_manifest(file_key, text, file_id:)
      JSON.parse(open(sub_key(file_key, 'manifest'), unb64(text), "manifest|#{file_id}"))
    end

    # A message box is bound to its sender and mailbox as well as its id.
    def seal_message(key, message, id:, from:, mailbox:)
      b64(seal(sub_key(key, 'message'), JSON.generate(message), "message|#{id}|#{from}|#{mailbox}"))
    end

    def open_message(key, text, id:, from:, mailbox:)
      JSON.parse(open(sub_key(key, 'message'), unb64(text), "message|#{id}|#{from}|#{mailbox}"))
    end

    # nonce(12) || ciphertext || tag(16). The nonce is random per call, so a
    # part encrypted again on a retry never reuses one under the same key.
    def seal(key, data, aad)
      cipher = OpenSSL::Cipher.new('aes-256-gcm').encrypt
      cipher.key = key
      nonce = SecureRandom.bytes(12)
      cipher.iv = nonce
      cipher.auth_data = "cf-inbox-file-v1|#{aad}"
      body = data.empty? ? ''.b : cipher.update(data)
      nonce + body + cipher.final + cipher.auth_tag(16)
    end

    def open(key, blob, aad)
      raise Invalid, 'truncated' if blob.bytesize < OVERHEAD

      cipher = OpenSSL::Cipher.new('aes-256-gcm').decrypt
      cipher.key = key
      cipher.iv = blob.byteslice(0, 12)
      cipher.auth_tag = blob.byteslice(-16, 16)
      cipher.auth_data = "cf-inbox-file-v1|#{aad}"
      body = blob.byteslice(12, blob.bytesize - OVERHEAD)
      (body.empty? ? ''.b : cipher.update(body)) + cipher.final
    rescue OpenSSL::Cipher::CipherError
      raise Invalid, 'does not decrypt: wrong key, wrong recipient or changed data'
    end

    def wrap_key(shared, eph_raw, recipient_raw, file_id, party)
      OpenSSL::KDF.hkdf(shared, salt: eph_raw + recipient_raw, info: "cf-inbox-wrap-v1|#{file_id}|#{party}", length: 32, hash: 'SHA256')
    end

    def sub_key(file_key, use)
      OpenSSL::KDF.hkdf(file_key, salt: '', info: "cf-inbox-#{use}-v1", length: 32, hash: 'SHA256')
    end

    def b64(bytes) = [ bytes ].pack('m0')

    def unb64(text)
      text.to_s.unpack1('m0')
    rescue ArgumentError
      raise Invalid, 'bad base64'
    end
  end
end
