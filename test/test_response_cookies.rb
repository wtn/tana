require "test_helper"
require "tana/server/compress"
require "tana/testing/transport"

class TestResponseCookies < Minitest::Test
  include TanaTest

  def setup
    @transport = Tana::Testing::Transport.new
    @response = Tana::Response.new(@transport, false)
  end

  def test_separate_headers_and_request_cookies
    request = Tana::Testing.request(@transport, "GET", "/", [["cookie", "sid=old"]])
    @response.set_cookie("sid", "new==", max_age: 3600, secure: true, http_only: true, same_site: :lax)
    @response.set_cookie("theme", "dark", path: "/ui", domain: "example.org", same_site: :strict)
    @response.finish
    assert_equal "old", request.cookies["sid"]
    assert_equal [
      ["set-cookie", "sid=new==; Path=/; Max-Age=3600; Secure; HttpOnly; SameSite=Lax"],
      ["set-cookie", "theme=dark; Path=/ui; Domain=example.org; SameSite=Strict"],
    ], @transport.fields
  end

  def test_expiration_and_prefixes_through_proxy
    proxy = Tana::Server::Compress::ProxyResponse.new(@response, 512, gzip_allowed: false)
    refute proxy.draining?
    proxy.set_cookie("__Host-id", "value", secure: true, same_site: :none, partitioned: true)
    proxy.delete_cookie("__Host-id", secure: true, same_site: :none, partitioned: true)
    proxy.delete_cookie("__Secure-id", path: "/a", domain: ".example.org", secure: true)
    proxy.set_cookie("x", "", max_age: 0)
    @response.finish
    assert_equal [
      ["set-cookie", "__Host-id=value; Path=/; Secure; SameSite=None; Partitioned"],
      ["set-cookie", "__Host-id=; Path=/; Max-Age=0; Secure; SameSite=None; Partitioned"],
      ["set-cookie", "__Secure-id=; Path=/a; Domain=.example.org; Max-Age=0; Secure"],
      ["set-cookie", "x=; Path=/; Max-Age=0"],
    ], @transport.fields
  end

  def test_rejects_invalid_fields_before_adding_a_cookie
    ["", "bad name", "x;y", "x=y", "x\n", "å"].each do |name|
      assert_rule("SET-COOKIE-NAME") { @response.set_cookie(name, "x") }
    end
    ["a;b", "a,b", "a b", "a\\b", "a\"b", "\r\n", "\0", "\x7f", "å"].each do |value|
      assert_rule("SET-COOKIE-VALUE") { @response.set_cookie("x", value) }
    end
    [
      { path: "bad" }, { path: "/; Secure" }, { path: "/\r\n" },
      { domain: "a; Secure" }, { domain: "a\n" }, { domain: "bad..test" },
      { domain: "\xff" }, { domain: "-bad.test" }, { domain: "a" * 64 },
      { max_age: -1 }, { max_age: "5" }, { same_site: :other },
    ].each do |attributes|
      assert_rule("SET-COOKIE-ATTRIBUTE") { @response.set_cookie("x", "y", **attributes) }
    end
    @response.finish
    assert_empty @transport.fields
  end

  def test_rejects_inconsistent_attributes
    [
      ["id", { same_site: :none }], ["id", { partitioned: true }],
      ["__Secure-id", {}], ["__Host-id", {}],
      ["__sEcUrE-id", {}], ["__host-id", { secure: true, path: "/app" }],
      ["__Host-id", { secure: true, path: "/app" }],
      ["__Host-id", { secure: true, domain: "example.org" }],
    ].each do |name, attributes|
      assert_rule("SET-COOKIE-SECURE") { @response.set_cookie(name, "x", **attributes) }
      assert_rule("SET-COOKIE-SECURE") { @response.delete_cookie(name, **attributes) }
    end
  end

  def test_cookies_after_the_head
    @response.write("body")
    assert_rule("RESPONSE-HEAD-SENT") { @response.set_cookie("x", "y") }
    assert_rule("RESPONSE-HEAD-SENT") { @response.delete_cookie("x") }
  end

  def test_set_cookie_rejects_trailing_space_in_path
    assert_rule("SET-COOKIE-ATTRIBUTE") { @response.set_cookie("sid", "1", path: "/app ", secure: true) }
  end
end
