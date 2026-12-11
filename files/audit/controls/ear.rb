ear_base_url = input('ear_url').sub(%r{/$}, '')
stack_version = input('stack_version')
target_arch = input('target_arch')
skip_tls_verify = input('insecure')

control 'ear-gpg-key' do
  impact 0.7
  title 'EAR serves the Elastic release-signing public key'
  desc 'EAR serves the Elastic release-signing public key'
  describe http("#{ear_base_url}/GPG-KEY-elasticsearch", ssl_verify: !skip_tls_verify) do
    its('status') { should eq 200 }
    its('body') { should match 'BEGIN PGP PUBLIC KEY BLOCK' }
  end
end

control 'ear-artifact-checksum' do
  impact 0.7
  title 'EAR serves stack artifacts + sha512 checksums'
  desc 'EAR serves stack artifacts + sha512 checksums'
  describe http("#{ear_base_url}/downloads/elasticsearch/elasticsearch-#{stack_version}-#{target_arch}.deb.sha512", ssl_verify: !skip_tls_verify) do
    its('status') { should eq 200 }
    its('body') { should match(/^[0-9a-f]{128}  elasticsearch-/) }
  end
end

control 'ear-endpoint-artifacts' do
  impact 0.5
  title 'EAR serves the Elastic Defend artifacts manifest'
  desc 'EAR serves the Elastic Defend artifacts manifest'
  describe http("#{ear_base_url}/downloads/endpoint/manifest/artifacts-#{stack_version}.zip", ssl_verify: !skip_tls_verify) do
    its('status') { should eq 200 }
  end
end

control 'ear-geoip-manifest' do
  impact 0.5
  title 'EAR serves the rewritten GeoIP downloader manifest'
  desc 'EAR serves the rewritten GeoIP downloader manifest'
  geoip_response = http("#{ear_base_url}/geoip/database.json", ssl_verify: !skip_tls_verify)
  describe geoip_response do
    its('status') { should eq 200 }
  end
  describe 'geoip manifest entries' do
    subject { JSON.parse(geoip_response.body) }
    it { should_not be_empty }
  end
end

control 'ear-kev-feed' do
  impact 0.5
  title 'EAR serves the mirrored CISA KEV feed'
  desc 'EAR serves the mirrored CISA KEV feed'
  kev_response = http("#{ear_base_url}/feeds/cisa/known_exploited_vulnerabilities.json", ssl_verify: !skip_tls_verify)
  describe kev_response do
    its('status') { should eq 200 }
  end
  describe json(content: kev_response.body) do
    its('title') { should eq 'CISA Catalog of Known Exploited Vulnerabilities' }
  end
end

# --- apt repository (dist/ear/apt, built by `task build:apt`) ---------------
# The signature check writes the fetched metadata to a temp dir and runs gpgv
# (shipped in the auditor image) on it, so it assumes the default local target
# that run.sh uses.
apt_suite = input('apt_suite', value: 'stable')
apt_url = "#{ear_base_url}/apt"
apt_dists = "#{apt_url}/dists/#{apt_suite}"
apt_index = "main/binary-#{target_arch}/Packages"
# deb Package name -> the download_ear.sh original it must be identical to
apt_debs = {
  'elasticsearch' => "elasticsearch/elasticsearch-#{stack_version}-#{target_arch}.deb",
  'kibana' => "kibana/kibana-#{stack_version}-#{target_arch}.deb",
  'logstash' => "logstash/logstash-#{stack_version}-#{target_arch}.deb",
  'elastic-agent' => "beats/elastic-agent/elastic-agent-#{stack_version}-#{target_arch}.deb",
}
# Version as packaged: logstash ships 1:<v>-1, the rest plain <v>
apt_version_re = /\A(\d+:)?#{Regexp.escape(stack_version)}(-\d+)?\z/
apt_get = ->(url) { http(url, ssl_verify: !skip_tls_verify) }
apt_stanzas = lambda do |text|
  text.split(/\n{2,}/).map { |s| s.scan(/^([\w-]+): (.*)$/).to_h }.reject(&:empty?)
end

control 'ear-apt-release' do
  impact 0.7
  title 'EAR serves the apt release metadata'
  desc "InRelease, Release and Release.gpg for suite #{apt_suite} (main/#{target_arch}), marked no-cache so clients revalidate"
  describe apt_get.call("#{apt_dists}/InRelease") do
    its('status') { should eq 200 }
    its('body') { should match(/\A-----BEGIN PGP SIGNED MESSAGE-----/) }
    its('body') { should match(/^Suite: #{Regexp.escape(apt_suite)}$/) }
    its('body') { should match(/^Components: (.+ )?main( |$)/) }
    its('body') { should match(/^Architectures: (.+ )?#{Regexp.escape(target_arch)}( |$)/) }
    its('headers.Cache-Control') { should cmp 'no-cache' }
  end
  %w(Release Release.gpg).each do |f|
    describe apt_get.call("#{apt_dists}/#{f}") do
      its('status') { should eq 200 }
    end
  end
end

control 'ear-apt-signature' do
  impact 1.0
  title 'apt release metadata verifies against the published EAR key'
  desc 'gpgv accepts InRelease and Release/Release.gpg with /apt/ear.gpg as the only trusted key'
  require 'tmpdir'
  dir = Dir.mktmpdir('ear-apt')
  { 'ear.gpg' => "#{apt_url}/ear.gpg", 'InRelease' => "#{apt_dists}/InRelease",
    'Release' => "#{apt_dists}/Release", 'Release.gpg' => "#{apt_dists}/Release.gpg" }.each do |f, url|
    File.binwrite(File.join(dir, f), apt_get.call(url).body.to_s)
  end
  describe command("gpgv --keyring #{dir}/ear.gpg #{dir}/InRelease") do
    its('exit_status') { should eq 0 }
    its('stderr') { should match 'Good signature' }
  end
  describe command("gpgv --keyring #{dir}/ear.gpg #{dir}/Release.gpg #{dir}/Release") do
    its('exit_status') { should eq 0 }
    its('stderr') { should match 'Good signature' }
  end
  describe apt_get.call("#{apt_url}/ear.asc") do
    its('status') { should eq 200 }
    its('body') { should match 'BEGIN PGP PUBLIC KEY BLOCK' }
  end
end

control 'ear-apt-index' do
  impact 0.7
  title 'apt package indices match the checksums signed in InRelease'
  desc "SHA256 of #{apt_index}(.gz) as served equals the InRelease entry (what apt checks before using them)"
  require 'digest'
  inrelease = apt_get.call("#{apt_dists}/InRelease").body.to_s
  signed = inrelease[/^SHA256:\n((?: .+\n?)+)/, 1].to_s.lines.to_h { |l| l.split.values_at(2, 0) }
  [apt_index, "#{apt_index}.gz"].each do |f|
    body = apt_get.call("#{apt_dists}/#{f}").body.to_s
    describe "#{f} sha256" do
      subject { Digest::SHA256.hexdigest(body) }
      it { should eq signed[f] }
    end
  end
end

control 'ear-apt-packages' do
  impact 0.7
  title "apt repository lists the #{stack_version} stack debs"
  desc "#{apt_index} has #{apt_debs.keys.join(', ')} at #{stack_version} for #{target_arch}"
  pkgs = apt_stanzas.call(apt_get.call("#{apt_dists}/#{apt_index}").body.to_s).to_h { |p| [p['Package'], p] }
  apt_debs.each_key do |name|
    describe "apt package #{name}" do
      subject { pkgs.fetch(name, {}) }
      its(['Version']) { should match apt_version_re }
      its(['Architecture']) { should eq target_arch }
      its(['Filename']) { should match %r{\Apool/main/} }
    end
  end
end

control 'ear-apt-pool' do
  impact 0.7
  title 'apt pool serves each indexed deb, identical in size to its download'
  desc 'HEAD of every pool file answers 200 with the Size from Packages, matching the downloads/ original'
  pkgs = apt_stanzas.call(apt_get.call("#{apt_dists}/#{apt_index}").body.to_s).to_h { |p| [p['Package'], p] }
  apt_debs.each do |name, download|
    pkg = pkgs.fetch(name, {})
    describe http("#{apt_url}/#{pkg['Filename']}", method: 'HEAD', ssl_verify: !skip_tls_verify) do
      its('status') { should eq 200 }
      its('headers.Content-Length') { should cmp pkg['Size'] }
    end
    describe http("#{ear_base_url}/downloads/#{download}", method: 'HEAD', ssl_verify: !skip_tls_verify) do
      its('headers.Content-Length') { should cmp pkg['Size'] }
    end
  end
end

control 'ear-apt-internal-hidden' do
  impact 0.5
  title "EAR doesn't expose reprepro state under /apt"
  desc 'reprepro conf/ and db/ live in .build/apt; Caddy refuses /apt/conf and /apt/db regardless'
  %w(conf/distributions db/packages.db conf/ db/).each do |p|
    describe apt_get.call("#{apt_url}/#{p}") do
      its('status') { should eq 404 }
    end
  end
end
