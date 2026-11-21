# Crystal-only: specs for the network of CrystalLLM::MXC sandboxes, the
# counterpart of the mxc gem's allow-list proxy and of the MXC SDK's private
# Bubblewrap network. The examples that start a sandbox are pending where
# its backend, or the network it asks for, cannot run on this machine.
require "./spec_helper"
require "./support/fake_sandbox"
require "file_utils"

# A server on *host* answering every request with 200 "ok".
private class OkServer
  getter port : Int32

  def initialize(host = "127.0.0.1")
    @server = TCPServer.new(host, 0)
    @port = @server.local_address.port
    spawn do
      while client = @server.accept?
        spawn(serve(client))
      end
    end
  end

  private def serve(client : TCPSocket) : Nil
    client.read_timeout = 5.seconds
    buffer = Bytes.new(4096)
    client.read(buffer)
    client << "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
    client.flush
  rescue IO::Error
  ensure
    client.close
  end

  def close : Nil
    @server.close
  end
end

private def with_server(host = "127.0.0.1", &)
  server = OkServer.new(host)
  begin
    yield server.port
  ensure
    server.close
  end
end

private def list(*entries : String) : CrystalLLM::MXC::EgressProxy::Allowlist
  CrystalLLM::MXC::EgressProxy::Allowlist.parse(entries.to_a)
end

private def ip(address : String) : Socket::IPAddress
  Socket::IPAddress.new(address, 0)
end

private def through_proxy(proxy : CrystalLLM::MXC::EgressProxy, request : String) : String
  uri = URI.parse(proxy.url)
  socket = TCPSocket.new(uri.host.not_nil!, uri.port.not_nil!)
  socket.read_timeout = 10.seconds
  socket << request
  socket.flush
  socket.gets_to_end
ensure
  socket.try(&.close)
end

private def curl(url : String) : String
  "curl -sS -m 10 -o /dev/null -w '%{http_code}' #{url}"
end

describe CrystalLLM::MXC::EgressProxy::Allowlist do
  it "allows exact hosts on the default ports" do
    allowlist = list("PyPI.org.")
    allowlist.permits?("pypi.org", 443).should be_true
    allowlist.permits?("pypi.org", 80).should be_true
    allowlist.permits?("pypi.org", 22).should be_false
    allowlist.permits?("evilpypi.org", 443).should be_false
    allowlist.permits?("files.pypi.org", 443).should be_false
  end

  it "matches a leading wildcard against subdomains only" do
    allowlist = list("*.pythonhosted.org")
    allowlist.permits?("files.pythonhosted.org", 443).should be_true
    allowlist.permits?("pythonhosted.org", 443).should be_false
    allowlist.permits?("evilpythonhosted.org", 443).should be_false
  end

  it "takes an explicit port, for IPv6 literals too" do
    allowlist = list("example.com:8443", "[2001:db8::1]:443")
    allowlist.permits?("example.com", 8443).should be_true
    allowlist.permits?("example.com", 443).should be_false
    allowlist.permits?("[2001:db8::1]", 443).should be_true
  end

  it "rejects entries it cannot read" do
    ["", "a b", "10.0.0.0/8", "foo.*.com", "x:0", "x:http"].each do |bad|
      expect_raises(ArgumentError) { list(bad) }
    end
    expect_raises(ArgumentError, %(invalid allow entry "foo.*.com": only a leading "*." wildcard is supported)) do
      list("foo.*.com")
    end
  end

  it "refuses private addresses unless the list names them" do
    allowlist = list("internal.example", "10.1.2.3")
    ["127.0.0.1", "10.0.0.5", "169.254.169.254", "::1", "fd00::1", "::ffff:127.0.0.1", "100.64.0.1"].each do |address|
      allowlist.address_permitted?(ip(address)).should be_false
    end
    allowlist.address_permitted?(ip("10.1.2.3")).should be_true
    allowlist.address_permitted?(ip("151.101.0.223")).should be_true
    allowlist.address_permitted?(ip("2a04:4e42::223")).should be_true
  end
end

describe CrystalLLM::MXC::EgressProxy do
  it "forwards requests and tunnels to allowed hosts, and refuses and records the others" do
    with_server do |port|
      proxy = CrystalLLM::MXC::EgressProxy.new(list("127.0.0.1:#{port}"))
      begin
        proxy.url.should match(%r{\Ahttp://127\.0\.0\.1:\d+\z})
        response = through_proxy(proxy, "GET http://127.0.0.1:#{port}/simple HTTP/1.1\r\nHost: x\r\n\r\n")
        response.should start_with("HTTP/1.1 200 OK")
        response.should end_with("ok")

        tunnel = through_proxy(proxy, "CONNECT 127.0.0.1:#{port} HTTP/1.1\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\n\r\n")
        tunnel.should start_with("HTTP/1.1 200 Connection Established\r\n\r\nHTTP/1.1 200 OK")

        refused = through_proxy(proxy, "GET http://127.0.0.1:#{port + 1}/ HTTP/1.1\r\n\r\n")
        refused.should start_with("HTTP/1.1 403 Forbidden")
        refused.should contain("mxc: egress to 127.0.0.1:#{port + 1} is not allowed (not in allow list)")

        named = through_proxy(proxy, "CONNECT localhost:#{port} HTTP/1.1\r\n\r\n")
        named.should start_with("HTTP/1.1 403 Forbidden")
        proxy.blocked.should eq(["127.0.0.1:#{port + 1}", "localhost:#{port}"])

        through_proxy(proxy, "GET /relative HTTP/1.1\r\n\r\n").should contain("400 Bad Request")
      ensure
        proxy.stop
      end
    end
  end

  it "refuses names that resolve to private addresses, even when listed" do
    with_server do |port|
      proxy = CrystalLLM::MXC::EgressProxy.new(list("localhost:#{port}"))
      begin
        response = through_proxy(proxy, "GET http://localhost:#{port}/ HTTP/1.1\r\n\r\n")
        response.should start_with("HTTP/1.1 403 Forbidden")
        response.should contain("resolves only to non-public addresses")
      ensure
        proxy.stop
      end
    end
  end
end

describe CrystalLLM::MXC::ProxyNetwork do
  it "renders the proxy-only and the open firewall as iptables-restore transactions" do
    proxy = CrystalLLM::MXC::ProxyNetwork::Plan.for_proxy("10.0.2.2", 41234_u16)
    CrystalLLM::MXC::ProxyNetwork.render_payloads(proxy, v6: false).should eq([<<-RULES])
      *filter
      :MXC_EGRESS - [0:0]
      :MXC_INGRESS - [0:0]
      -A MXC_EGRESS -o lo -j ACCEPT
      -A MXC_EGRESS -p tcp -d 10.0.2.2 --dport 41234 -j ACCEPT
      -A MXC_EGRESS -j DROP
      -A MXC_INGRESS -i lo -j ACCEPT
      -A MXC_INGRESS -m state --state ESTABLISHED,RELATED -j ACCEPT
      -A MXC_INGRESS -m state --state NEW -j DROP
      -A MXC_INGRESS -j DROP
      -A OUTPUT -j MXC_EGRESS
      -A INPUT -j MXC_INGRESS
      COMMIT

      RULES
    CrystalLLM::MXC::ProxyNetwork.render_payloads(proxy, v6: true).first.should contain("-A MXC_EGRESS -o lo -j ACCEPT\n-A MXC_EGRESS -j DROP\n")

    open = CrystalLLM::MXC::ProxyNetwork::Plan.for_network
    v4 = CrystalLLM::MXC::ProxyNetwork.render_payloads(open, v6: false).first
    v4.should contain("-A MXC_EGRESS -o lo -j ACCEPT\n-A MXC_EGRESS -d 10.0.2.2/32 -j DROP\n-A MXC_EGRESS -j ACCEPT\n")
    CrystalLLM::MXC::ProxyNetwork.render_payloads(open, v6: true).first.should contain("-A MXC_EGRESS -j ACCEPT\n")
    open.admits?("udp", "10.0.2.3", 53_u16).should be_true
    open.admits?("tcp", "10.0.2.2", 8080_u16).should be_false
    proxy.admits?("tcp", "10.0.2.2", 41234_u16).should be_true
    proxy.admits?("tcp", "10.0.2.2", 41235_u16).should be_false
    CrystalLLM::MXC::ProxyNetwork.payload_file_name(false, 2, 3).should eq("rules.v4.002")
    CrystalLLM::MXC::ProxyNetwork.payload_file_name(true, 7, 1200).should eq("rules.v6.0007")
  end

  it "hands the sandbox the proxy at slirp's gateway" do
    CrystalLLM::MXC::ProxyNetwork.sandbox_proxy("http://127.0.0.1:41234").should eq({"http://10.0.2.2:41234", "10.0.2.2", 41234_u16})
    CrystalLLM::MXC::ProxyNetwork.sandbox_proxy("http://192.0.2.7:3128").should eq({"http://192.0.2.7:3128", "192.0.2.7", 3128_u16})
    expect_raises(CrystalLLM::MXC::Error, /inside the sandbox's own network/) do
      CrystalLLM::MXC::ProxyNetwork.sandbox_proxy("http://10.0.2.9:3128")
    end
  end

  it "points a host with loopback nameservers at slirp's DNS forwarder" do
    directory = File.tempname("crystal_llm-mxc-net")
    Dir.mkdir(directory)
    begin
      stub = File.join(directory, "stub-resolv.conf")
      File.write(stub, "# managed\nnameserver 127.0.0.53\noptions edns0 trust-ad\nsearch lan\n")
      link = File.join(directory, "resolv.conf")
      File.symlink(stub, link)
      warnings = [] of String
      pin = CrystalLLM::MXC::ProxyNetwork::ResolverPin.from_resolver(link, [] of String, [] of String, [] of String, warnings).not_nil!
      pin.destination.should eq(File.realpath(stub))
      pin.contents.should eq("nameserver 10.0.2.3\noptions edns0 trust-ad\nsearch lan\n")
      warnings.should be_empty

      CrystalLLM::MXC::ProxyNetwork::ResolverPin.from_resolver(link, [] of String, [] of String, [directory], warnings).should be_nil
      warnings.last.should contain("the filesystem policy denies")

      File.write(stub, "nameserver 127.0.0.53\nnameserver 192.168.1.1\n")
      CrystalLLM::MXC::ProxyNetwork::ResolverPin.from_resolver(link, [] of String, [] of String, [] of String, warnings).should be_nil
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  it "joins the supervisor's user namespace and gives the command only the proxy's variables" do
    args = CrystalLLM::MXC::Bubblewrap.arguments("env", readonly: [] of String, readwrite: [] of String,
      denied: [] of String, denied_files: Set(String).new,
      env: [{"PATH", "/usr/bin"}, {"https_proxy", "http://elsewhere"}, {"NO_PROXY", "*"}, {"LANG", "C"}],
      directory: nil, as_pid_1: false, status_fd: nil, external_userns: true, proxy_url: "http://10.0.2.2:41234")
    args.should_not contain("--unshare-user")
    args.should contain("--unshare-net")
    setenv = args.each_index.select { |index| args[index] == "--setenv" }.map { |index| {args[index + 1], args[index + 2]} }.to_a
    setenv.should eq([{"PATH", "/usr/bin"}, {"LANG", "C"}] +
                     CrystalLLM::MXC::ProxyNetwork::PROXY_SET_KEYS.map { |key| {key, "http://10.0.2.2:41234"} })
    args.last(4).should eq(["--", "sh", "-c", "env"])
  end
end

describe CrystalLLM::MXC::Preflight do
  it "asks for slirp4netns, iptables, and util-linux, then a usable TUN device" do
    error = CrystalLLM::MXC::Preflight.problem(network: true, path: "/nonexistent").not_nil!
    error.message.should eq("Network access from a sandbox needs slirp4netns, iptables, ip6tables, iptables-restore, " \
                            "ip6tables-restore, nsenter, unshare on PATH")
    error.remediation.not_nil!.should contain("apt-get install slirp4netns iptables util-linux")
    CrystalLLM::MXC::Preflight.problem(network: false, path: "/nonexistent").should be_nil

    directory = File.tempname("crystal_llm-mxc-tools")
    Dir.mkdir(directory)
    begin
      CrystalLLM::MXC::Preflight::NETWORK_TOOLS.each do |tool|
        File.write(File.join(directory, tool), "")
        File.chmod(File.join(directory, tool), 0o755)
      end
      error = CrystalLLM::MXC::Preflight.problem(network: {allow: ["pypi.org"]}, path: directory,
        tun: File.join(directory, "tun")).not_nil!
      error.message.should eq("Network access from a sandbox needs a usable #{directory}/tun")
      CrystalLLM::MXC::Preflight.problem(network: true, path: directory, tun: File::NULL).should be_nil
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  it "refuses any network on Landlock" do
    expect_raises(CrystalLLM::MXC::UnsupportedError, "Host allow-lists are not supported on Landlock") do
      CrystalLLM::MXC::Sandbox.new(backend: :landlock).with_network(allow: ["pypi.org"]).run("true")
    end
    expect_raises(CrystalLLM::MXC::Error, /\ALandlock: runtimeConfig.networkProxy is not supported/) do
      CrystalLLM::MXC::Landlock.check_network!(network: false, proxy: true)
    end
    expect_raises(CrystalLLM::MXC::Error, /\ALandlock: network.egress.default='allow' with inbound connections/) do
      CrystalLLM::MXC::Landlock.check_network!(network: true, proxy: false)
    end
    CrystalLLM::MXC::Landlock.check_network!(network: false, proxy: false)
  end
end

describe "CrystalLLM::MXC sandboxes with a network" do
  it "reaches allow-listed hosts through the proxy" do
    with_server do |port|
      SandboxBackend.require!({allow: ["127.0.0.1:#{port}"]})
      result = CrystalLLM::MXC.run(curl("http://127.0.0.1:#{port}/"), network: {allow: ["127.0.0.1:#{port}"]},
        backend: SandboxBackend.name, timeout: 30)
      result.stdout.should eq("200")
      result.blocked.should be_empty
    end
  end

  it "refuses other hosts and reports them" do
    with_server do |port|
      SandboxBackend.require!({allow: ["pypi.org"]})
      result = CrystalLLM::MXC.run(curl("http://127.0.0.1:#{port}/"), network: {allow: ["pypi.org"]},
        backend: SandboxBackend.name, timeout: 30)
      result.stdout.should eq("403")
      result.blocked.should eq(["127.0.0.1:#{port}"])
    end
  end

  it "fails connections that bypass the proxy" do
    with_server do |port|
      SandboxBackend.require!({allow: ["127.0.0.1:#{port}"]})
      result = CrystalLLM::MXC.run("curl -sS -m 5 --noproxy '*' http://10.0.2.2:#{port}/",
        network: {allow: ["127.0.0.1:#{port}"]}, backend: SandboxBackend.name, timeout: 30)
      result.success?.should be_false
    end
  end

  it "gives the command the proxy's variables in place of its own" do
    SandboxBackend.require!({allow: ["pypi.org"]})
    result = CrystalLLM::MXC.run("env | grep -i _proxy= | sort", network: {allow: ["pypi.org"]},
      env: {"HTTP_PROXY" => "http://elsewhere:1", "NO_PROXY" => "*"}, backend: SandboxBackend.name, timeout: 30)
    lines = result.stdout.lines
    lines.size.should eq(8)
    url = lines.first.partition('=')[2]
    url.should match(%r{\Ahttp://10\.0\.2\.2:\d+\z})
    lines.map(&.partition('=')[0]).sort.should eq(CrystalLLM::MXC::ProxyNetwork::PROXY_SET_KEYS.sort)
    lines.all?(&.ends_with?("=#{url}")).should be_true
  end

  # A systemd-resolved host's /etc/resolv.conf is a symlink, which the
  # sandbox already has through its /etc mount, and which code execution
  # grants, with its target, to every sandbox with a network.
  it "grants a symlink that a broader mount already shows, as systemd-resolved's /etc/resolv.conf is" do
    networks = [{allow: ["pypi.org"]}, true]
    networks.each { |network| SandboxBackend.require!(network) }
    directory = File.tempname("crystal_llm-mxc-links")
    Dir.mkdir_p(File.join(directory, "real"))
    begin
      directory = File.realpath(directory)
      File.write(File.join(directory, "real", "resolv.conf"), "nameserver 192.0.2.1\n")
      link = File.join(directory, "resolv.conf")
      File.symlink("real/resolv.conf", link)
      networks.each do |network|
        result = CrystalLLM::MXC.run("cat #{link}; readlink #{link}", network: network,
          readable: [directory, link, File.realpath(link)], backend: SandboxBackend.name, timeout: 30)
        result.stdout.should eq("nameserver 192.0.2.1\nreal/resolv.conf\n")
      end
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  it "reports bwrap's own reason when bwrap exits before the network is up" do
    SandboxBackend.require!({allow: ["pypi.org"]})
    missing = File.tempname("crystal_llm-mxc-missing")
    expect_raises(CrystalLLM::MXC::Error, "Bubblewrap could not start the sandbox: bwrap: Can't find source path #{missing}") do
      CrystalLLM::MXC.run("true", network: {allow: ["pypi.org"]}, readable: [missing], backend: SandboxBackend.name,
        timeout: 30)
    end
  end

  it "rejects malformed allow-lists" do
    SandboxBackend.require!({allow: ["pypi.org"]})
    expect_raises(ArgumentError) { CrystalLLM::MXC.run("true", network: {allow: ["10.0.0.0/8"]}, backend: SandboxBackend.name) }
    expect_raises(ArgumentError) { CrystalLLM::MXC.run("true", network: {allow: ["foo.*.com"]}, backend: SandboxBackend.name) }
  end

  it "opens the whole network but the host's loopback with network: true" do
    SandboxBackend.require!(true)
    with_server do |port|
      result = CrystalLLM::MXC.run("cat /proc/net/route; curl -sS -m 5 http://10.0.2.2:#{port}/ || echo refused",
        network: true, backend: SandboxBackend.name, timeout: 30)
      result.stdout.should match(/^tap0\s+00000000\s+0202000A/m)
      result.stdout.should end_with("refused\n")
    end

    # A server on an address of its own, which the specs can add inside the
    # network namespace `script/spec` runs them in.
    address = "192.0.2.77"
    added = Process.run("ip", ["addr", "add", "#{address}/32", "dev", "lo"], error: Process::Redirect::Close).success? rescue false
    next unless added

    begin
      with_server(address) do |port|
        result = CrystalLLM::MXC.run(curl("http://#{address}:#{port}/"), network: true, backend: SandboxBackend.name,
          timeout: 30)
        result.stdout.should eq("200")
      end
    ensure
      Process.run("ip", ["addr", "del", "#{address}/32", "dev", "lo"], error: Process::Redirect::Close)
    end
  end
end
