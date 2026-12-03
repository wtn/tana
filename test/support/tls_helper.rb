require "openssl"

# A certificate for localhost and 127.0.0.1 signed by a test CA, made
# once per process.
module TLSTest
  # A certificate for localhost signed by a CA, and the two PEM texts.
  def self.certificates
    @certificates ||= begin
      ca_key = OpenSSL::PKey::EC.generate("prime256v1")
      ca = certificate("/CN=Tana Test CA", ca_key, nil, nil, true)
      key = OpenSSL::PKey::EC.generate("prime256v1")
      leaf = certificate("/CN=localhost", key, ca, ca_key, false)
      { ca: ca, chain: leaf.to_pem + ca.to_pem, key: key.to_pem }
    end
  end

  def self.certificate(name, key, issuer, issuer_key, authority)
    one = OpenSSL::X509::Certificate.new
    one.version = 2
    one.serial = authority ? 1 : 2
    one.subject = OpenSSL::X509::Name.parse(name)
    one.issuer = issuer ? issuer.subject : one.subject
    one.public_key = key
    one.not_before = Time.now - 60
    one.not_after = Time.now + 3600
    extensions = OpenSSL::X509::ExtensionFactory.new
    extensions.subject_certificate = one
    extensions.issuer_certificate = issuer || one
    one.add_extension(extensions.create_extension("basicConstraints", authority ? "CA:TRUE" : "CA:FALSE", true))
    one.add_extension(extensions.create_extension("keyUsage", "keyCertSign,cRLSign", true)) if authority
    one.add_extension(extensions.create_extension("subjectKeyIdentifier", "hash"))
    one.add_extension(extensions.create_extension("authorityKeyIdentifier", "keyid:always")) unless authority
    one.add_extension(extensions.create_extension("subjectAltName", "DNS:localhost,IP:127.0.0.1,IP:::1")) unless authority
    one.sign(issuer_key || key, "SHA256")
    one
  end

  # { ca:, chain:, key: }: the CA certificate, and the PEM texts of
  # the chain and of the key.
  def certificates
    TLSTest.certificates
  end
end
