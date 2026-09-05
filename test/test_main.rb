# frozen_string_literal: true

# ─── Coverage (must start before loading main.rb) ─────────────────────────────
unless defined?(Coverage) && Coverage.running?
  require 'coverage'
  Coverage.start
end

# ─── Dependencies ─────────────────────────────────────────────────────────────
require 'rspec'
require 'rspec/core/formatters/base_formatter'
require 'open3'
require 'fileutils'
require 'tmpdir'

MAIN_RB      = File.expand_path('../main.rb', __dir__)
PROJECT_ROOT = File.dirname(MAIN_RB)

require MAIN_RB

# ─── Custom Formatter ─────────────────────────────────────────────────────────
class ReadableFormatter < RSpec::Core::Formatters::BaseFormatter
  RSpec::Core::Formatters.register(
    self,
    :example_group_started,
    :example_group_finished,
    :example_passed,
    :example_failed,
    :example_pending,
    :dump_summary
  )

  PASS  = "\e[32;1m[ PASS ]\e[0m"
  FAIL  = "\e[31;1m[ FAIL ]\e[0m"
  ERROR = "\e[31;1m[ERROR ]\e[0m"
  SKIP  = "\e[33;1m[ SKIP ]\e[0m"

  DIVIDER     = "\e[90m#{'─' * 72}\e[0m"
  DIVIDER_FAT = "\e[90m#{'═' * 72}\e[0m"

  def initialize(output)
    super
    @depth    = 0
    @failures = []
    @counts   = { passed: 0, failed: 0, pending: 0 }
  end

  # Top-level describe groups cycle through distinct colors
  GROUP_COLORS = [
    "\e[34;1m",  # bold blue
    "\e[35;1m",  # bold magenta
    "\e[36;1m",  # bold cyan
    "\e[33;1m"   # bold yellow
  ].freeze

  def example_group_started(notification)
    group = notification.group
    if group.parent_groups.size <= 1
      output.puts if @depth.zero?
      color = GROUP_COLORS[@depth % GROUP_COLORS.size]
      output.puts "  #{color}#{group.description}\e[0m"
    else
      output.puts "    #{'  ' * (@depth - 1)}\e[90m▸ \e[0m\e[37m#{group.description}\e[0m"
    end
    @depth += 1
  end

  def example_group_finished(_notification)
    @depth -= 1 if @depth > 0
  end

  def example_passed(notification)
    @counts[:passed] += 1
    print_example(PASS, notification.example)
  end

  def example_failed(notification)
    @counts[:failed] += 1
    ex    = notification.example
    exc   = ex.execution_result.exception
    badge = exc.is_a?(RSpec::Expectations::ExpectationNotMetError) ? FAIL : ERROR
    print_example(badge, ex)
    @failures << notification
  end

  def example_pending(notification)
    @counts[:pending] += 1
    ex = notification.example
    output.puts "    #{'  ' * [0, @depth - 1].max}#{SKIP}  #{ex.description}"
  end

  def dump_summary(notification)
    output.puts
    output.puts DIVIDER_FAT

    unless @failures.empty?
      output.puts "\n  \e[1;31mFailures:\e[0m\n"
      @failures.each_with_index do |n, i|
        ex  = n.example
        exc = ex.execution_result.exception
        output.puts "  \e[1m#{i + 1}) #{ex.full_description}\e[0m"
        exc.message.lines.first(6).each do |line|
          output.puts "     \e[31m#{line.rstrip}\e[0m"
        end
        output.puts "     \e[90m# #{ex.location}\e[0m"
        output.puts
      end
      output.puts DIVIDER
    end

    t   = notification.examples.size
    p   = @counts[:passed]
    f   = @counts[:failed]
    s   = @counts[:pending]
    sec = format('%.3fs', notification.duration)

    parts = ["\e[32m#{p} passed\e[0m"]
    parts << "\e[31m#{f} failed\e[0m"  if f > 0
    parts << "\e[33m#{s} pending\e[0m" if s > 0

    overall = f.zero? ? "\e[32;1m✔  All #{t} tests passed\e[0m" : "\e[31;1m✖  #{f} of #{t} tests failed\e[0m"
    output.puts "\n  #{overall}"
    output.puts "  #{parts.join('  |  ')}  \e[90m(#{sec})\e[0m"
    output.puts DIVIDER_FAT
  end

  private

  def print_example(badge, example)
    indent = '  ' * [0, @depth - 1].max
    time   = format('%.3fs', example.execution_result.run_time)
    output.puts "    #{indent}#{badge}  #{example.description}  \e[90m(#{time})\e[0m"
  end
end

# ─── Helpers ──────────────────────────────────────────────────────────────────

# Temporarily override ENV for the duration of the block. A nil value UNSETS the
# key, so a variable leaking in from the developer's shell can never mask a test.
def with_env(vars)
  saved = vars.keys.to_h { |k| [k, ENV[k]] }
  vars.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  yield
ensure
  saved.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
end

# Create a stub `curl` so the subprocess tests never reach firebase.tools.
# It mimics `curl -L <url> -o <path>` by writing a stub `firebase` CLI at <path>.
# Two escape hatches drive the negative paths:
#   STUB_CURL_EXIT     - exit status of the download itself
#   STUB_FIREBASE_EXIT - exit status baked into the stub `firebase` binary
def build_stub_bin(root)
  bin = File.join(root, 'stubbin')
  FileUtils.mkdir_p(bin)
  path = File.join(bin, 'curl')
  File.write(path, <<~'SH')
    #!/bin/sh
    echo "STUB-curl $*"
    out=""
    prev=""
    for arg in "$@"; do
      if [ "$prev" = "-o" ]; then out="$arg"; fi
      prev="$arg"
    done
    if [ -n "$out" ]; then
      printf '#!/bin/sh\necho "STUB-firebase $*"\nexit %s\n' "${STUB_FIREBASE_EXIT:-0}" > "$out"
    fi
    exit "${STUB_CURL_EXIT:-0}"
  SH
  FileUtils.chmod(0o755, path)
  bin
end

# Directory where child processes drop their coverage snapshots, so the report
# reflects the guarded top-level block as well as the in-process functions.
COVERAGE_DIR = Dir.mktmpdir('firebase_cov')

# Preloaded into every child with `ruby -r<helper> main.rb`, which keeps
# main.rb as $PROGRAM_NAME so its top-level guard still fires.
COVERAGE_HELPER = File.join(COVERAGE_DIR, 'cov_helper.rb')
File.write(COVERAGE_HELPER, <<~HELPER)
  require 'coverage'
  Coverage.start
  at_exit do
    dir = ENV['AC_TEST_COVERAGE_DIR']
    next if dir.nil? || dir.empty?

    result = begin
      Coverage.result(stop: false, clear: false)
    rescue ArgumentError
      Coverage.result
    end
    target = result.keys.find { |p| p.to_s.end_with?('main.rb') }
    next if target.nil?

    counts = result[target].map { |c| c.nil? ? '-' : c }.join(',')
    File.write(File.join(dir, "cov-\#{Process.pid}.txt"), counts)
  end
HELPER

# Merge every child snapshot into a single line-count array.
def subprocess_coverage
  Dir.glob(File.join(COVERAGE_DIR, 'cov-*.txt')).each_with_object([]) do |file, acc|
    File.read(file).split(',').each_with_index do |cell, i|
      next if cell == '-'

      acc[i] = (acc[i] || 0) + cell.to_i
    end
  end
end

# Run main.rb in a subprocess with the given ENV overrides. Every input the
# component reads is unset by default, so the parent environment can never leak
# into a validation test.
def run_main(env = {}, stub_bin: nil)
  child_env = {
    'AC_FIREBASE_VERSION'            => nil,
    'AC_FIREBASE_APP_PATH'           => nil,
    'AC_FIREBASE_APP_ID'             => nil,
    'AC_FIREBASE_TOKEN'              => nil,
    'GOOGLE_APPLICATION_CREDENTIALS' => nil,
    'AC_FIREBASE_RELEASE_NOTES'      => nil,
    'AC_FIREBASE_RELEASE_NOTES_PATH' => nil,
    'AC_FIREBASE_GROUPS'             => nil,
    'AC_FIREBASE_EXTRA_PARAMETERS'   => nil,
    'AC_TEMP_DIR'                    => nil
  }.merge(env)
  child_env['PATH'] = "#{stub_bin}#{File::PATH_SEPARATOR}#{ENV.fetch('PATH', '')}" if stub_bin
  child_env['AC_TEST_COVERAGE_DIR'] = COVERAGE_DIR
  Open3.capture3(child_env, 'ruby', "-r#{COVERAGE_HELPER}", MAIN_RB)
end

# The `@@[command] ...` line for the CLI download. `run_command` captures the
# child's stdout instead of streaming it, so the echoed command is the only
# trace the download leaves on the step's own stdout.
def download_command(stdout)
  stdout.lines.map(&:chomp).find { |line| line.start_with?('@@[command] curl -L ') }
end

# The `@@[command] ...` line for the firebase invocation (not the curl/chmod ones).
def distribute_command(stdout)
  stdout.lines.map(&:chomp).find do |line|
    line.start_with?('@@[command] ') && line.include?('appdistribution:distribute')
  end
end

# ─── Tests ────────────────────────────────────────────────────────────────────

RSpec.describe 'Required libraries' do
  %w[English os pathname fileutils].each do |lib|
    it "loads '#{lib}'" do
      expect { require lib }.not_to raise_error
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe 'main.rb loading contract' do
  it 'is requireable without executing the workflow step' do
    expect(defined?(get_env_variable)).to eq('method')
    expect(defined?(run_command)).to eq('method')
    expect(defined?(install_firebase)).to eq('method')
  end

  it 'guards its top-level code with __FILE__ == $PROGRAM_NAME' do
    expect(File.read(MAIN_RB)).to include('if __FILE__ == $PROGRAM_NAME')
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#get_env_variable' do
  context 'happy path' do
    it 'returns the value when the variable is set' do
      with_env('AC_FIREBASE_TEST_KEY' => 'value') do
        expect(get_env_variable('AC_FIREBASE_TEST_KEY')).to eq('value')
      end
    end

    it 'preserves whitespace-only values verbatim' do
      with_env('AC_FIREBASE_TEST_KEY' => '   ') do
        expect(get_env_variable('AC_FIREBASE_TEST_KEY')).to eq('   ')
      end
    end

    it 'preserves values that contain spaces' do
      with_env('AC_FIREBASE_TEST_KEY' => 'group one, group two') do
        expect(get_env_variable('AC_FIREBASE_TEST_KEY')).to eq('group one, group two')
      end
    end
  end

  context 'negative path' do
    it 'returns nil when the variable is unset' do
      with_env('AC_FIREBASE_TEST_KEY' => nil) do
        expect(get_env_variable('AC_FIREBASE_TEST_KEY')).to be_nil
      end
    end

    it 'returns nil when the variable is an empty string' do
      with_env('AC_FIREBASE_TEST_KEY' => '') do
        expect(get_env_variable('AC_FIREBASE_TEST_KEY')).to be_nil
      end
    end

    it 'returns nil for a key that was never defined' do
      expect(get_env_variable('AC_FIREBASE_DEFINITELY_NOT_SET_XYZ')).to be_nil
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#run_command' do
  context 'happy path' do
    before { allow($stdout).to receive(:puts) }

    it 'returns the captured stdout of the command' do
      expect(run_command('echo hello')).to eq("hello\n")
    end

    it 'returns an empty string for a command that prints nothing' do
      expect(run_command('true')).to eq('')
    end

    it 'echoes the command with the @@[command] prefix' do
      allow($stdout).to receive(:puts).and_call_original
      expect { run_command('true') }.to output("@@[command] true\n").to_stdout
    end
  end

  context 'error branch' do
    before { allow($stdout).to receive(:puts) }

    it 'raises when the command returns a non-zero status' do
      expect { run_command('false') }.to raise_error(RuntimeError, /Command failed/)
    end

    it 'includes the captured output in the error message' do
      expect { run_command("sh -c 'echo boom; exit 4'") }
        .to raise_error(RuntimeError, /boom/)
    end

    it 'raises when the command cannot be found' do
      expect { run_command('ac_no_such_command_xyz 2>/dev/null') }
        .to raise_error(RuntimeError, /Command failed/)
    end
  end

  context 'empty / nil input' do
    before { allow($stdout).to receive(:puts) }

    it 'raises Errno::ENOENT for an empty command' do
      expect { run_command('') }.to raise_error(Errno::ENOENT)
    end

    it 'raises Errno::ENOENT for a nil command, which interpolates to an empty string' do
      expect { run_command(nil) }.to raise_error(Errno::ENOENT)
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#install_firebase' do
  let(:tmpdir) { Dir.mktmpdir('firebase_install_test') }
  let(:target) { File.join(tmpdir, 'firebasetools') }

  # Never shell out: record the composed commands instead of running them.
  before do
    @commands = []
    allow(self).to receive(:run_command) do |cmd|
      @commands << cmd
      ''
    end
  end

  after { FileUtils.rm_rf(tmpdir) }

  context 'happy path' do
    it 'creates the destination directory' do
      with_env('AC_FIREBASE_VERSION' => nil) { install_firebase(target) }
      expect(File.directory?(target)).to be(true)
    end

    it 'downloads the CLI and then makes it executable, in that order' do
      with_env('AC_FIREBASE_VERSION' => nil) { install_firebase(target) }
      expect(@commands.size).to eq(2)
      expect(@commands[0]).to start_with('curl -L https://firebase.tools/bin/')
      expect(@commands[1]).to eq("chmod +rx #{target}/firebase")
    end

    it 'downloads into <path>/firebase' do
      with_env('AC_FIREBASE_VERSION' => nil) { install_firebase(target) }
      expect(@commands[0]).to end_with("-o #{target}/firebase")
    end
  end

  context 'version resolution' do
    it 'defaults to latest when AC_FIREBASE_VERSION is unset' do
      with_env('AC_FIREBASE_VERSION' => nil) { install_firebase(target) }
      expect(@commands[0]).to match(%r{firebase\.tools/bin/(macos|linux)/latest\b})
    end

    it 'defaults to latest when AC_FIREBASE_VERSION is an empty string' do
      with_env('AC_FIREBASE_VERSION' => '') { install_firebase(target) }
      expect(@commands[0]).to match(%r{firebase\.tools/bin/(macos|linux)/latest\b})
    end

    it 'pins the version when AC_FIREBASE_VERSION is set' do
      with_env('AC_FIREBASE_VERSION' => 'v11.11.0') { install_firebase(target) }
      expect(@commands[0]).to match(%r{firebase\.tools/bin/(macos|linux)/v11\.11\.0\b})
    end
  end

  context 'platform resolution' do
    it 'uses the macos build on macOS' do
      allow(OS).to receive(:mac?).and_return(true)
      with_env('AC_FIREBASE_VERSION' => nil) { install_firebase(target) }
      expect(@commands[0]).to include('firebase.tools/bin/macos/')
    end

    it 'uses the linux build off macOS' do
      allow(OS).to receive(:mac?).and_return(false)
      with_env('AC_FIREBASE_VERSION' => nil) { install_firebase(target) }
      expect(@commands[0]).to include('firebase.tools/bin/linux/')
    end
  end

  context 'existing directory' do
    it 'reuses a directory that already exists' do
      FileUtils.mkdir_p(target)
      with_env('AC_FIREBASE_VERSION' => nil) { install_firebase(target) }
      expect(File.directory?(target)).to be(true)
      expect(@commands.size).to eq(2)
    end

    it 'creates missing intermediate directories' do
      nested = File.join(tmpdir, 'a', 'b', 'firebasetools')
      with_env('AC_FIREBASE_VERSION' => nil) { install_firebase(nested) }
      expect(File.directory?(nested)).to be(true)
    end
  end

  context 'error branch' do
    it 'raises TypeError for a nil path' do
      expect { install_firebase(nil) }.to raise_error(TypeError)
    end

    it 'raises Errno::EEXIST when the path is an existing file' do
      file = File.join(tmpdir, 'firebasetools')
      File.write(file, 'not a directory')
      expect { install_firebase(file) }.to raise_error(Errno::EEXIST)
    end

    it 'propagates the download failure and never runs chmod' do
      allow(self).to receive(:run_command) do |cmd|
        @commands << cmd
        raise 'Command failed. Check logs for details'
      end
      expect { install_firebase(target) }.to raise_error(RuntimeError, /Command failed/)
      expect(@commands.size).to eq(1)
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe 'ENV validation' do
  let(:tmpdir)   { Dir.mktmpdir('firebase_env_test') }
  let(:stub_bin) { build_stub_bin(tmpdir) }
  let(:base_env) do
    {
      'AC_FIREBASE_APP_PATH' => '/tmp/MyApp.apk',
      'AC_FIREBASE_APP_ID'   => '1:1234567890:android:abcdef',
      'AC_FIREBASE_TOKEN'    => 'refresh-token',
      'AC_TEMP_DIR'          => tmpdir
    }
  end

  after { FileUtils.rm_rf(tmpdir) }

  describe 'AC_FIREBASE_APP_PATH' do
    it 'fails when missing' do
      _out, err, status = run_main(base_env.merge('AC_FIREBASE_APP_PATH' => nil), stub_bin: stub_bin)
      expect(status.exitstatus).not_to eq(0)
      expect(err).to include('Build path is empty')
    end

    it 'fails when empty' do
      _out, err, status = run_main(base_env.merge('AC_FIREBASE_APP_PATH' => ''), stub_bin: stub_bin)
      expect(status.exitstatus).not_to eq(0)
      expect(err).to include('Build path is empty')
    end

    it 'is passed through to the distribute command when set' do
      out, _err, status = run_main(base_env, stub_bin: stub_bin)
      expect(status.exitstatus).to eq(0)
      expect(distribute_command(out)).to include('appdistribution:distribute "/tmp/MyApp.apk"')
    end
  end

  describe 'AC_FIREBASE_APP_ID' do
    it 'fails when missing' do
      _out, err, status = run_main(base_env.merge('AC_FIREBASE_APP_ID' => nil), stub_bin: stub_bin)
      expect(status.exitstatus).not_to eq(0)
      expect(err).to include('App id is empty')
    end

    it 'fails when empty' do
      _out, err, status = run_main(base_env.merge('AC_FIREBASE_APP_ID' => ''), stub_bin: stub_bin)
      expect(status.exitstatus).not_to eq(0)
      expect(err).to include('App id is empty')
    end

    it 'is passed through as --app when set' do
      out, _err, status = run_main(base_env, stub_bin: stub_bin)
      expect(status.exitstatus).to eq(0)
      expect(distribute_command(out)).to include('--app "1:1234567890:android:abcdef"')
    end
  end

  describe 'credentials' do
    it 'fails when neither a token nor a service account is provided' do
      _out, err, status = run_main(base_env.merge('AC_FIREBASE_TOKEN' => nil), stub_bin: stub_bin)
      expect(status.exitstatus).not_to eq(0)
      expect(err).to include('No token or service account provided.')
    end

    it 'fails when both are empty strings' do
      env = base_env.merge('AC_FIREBASE_TOKEN' => '', 'GOOGLE_APPLICATION_CREDENTIALS' => '')
      _out, err, status = run_main(env, stub_bin: stub_bin)
      expect(status.exitstatus).not_to eq(0)
      expect(err).to include('No token or service account provided.')
    end

    it 'fails when both a token and a service account are provided' do
      env = base_env.merge('GOOGLE_APPLICATION_CREDENTIALS' => '/tmp/sa.json')
      _out, err, status = run_main(env, stub_bin: stub_bin)
      expect(status.exitstatus).not_to eq(0)
      expect(err).to include('Either use token or service account, not both.')
    end

    it 'accepts a token on its own' do
      out, _err, status = run_main(base_env, stub_bin: stub_bin)
      expect(status.exitstatus).to eq(0)
      expect(distribute_command(out)).to include('--token "refresh-token"')
    end

    it 'accepts a service account on its own' do
      env = base_env.merge('AC_FIREBASE_TOKEN' => nil, 'GOOGLE_APPLICATION_CREDENTIALS' => '/tmp/sa.json')
      out, _err, status = run_main(env, stub_bin: stub_bin)
      expect(status.exitstatus).to eq(0)
      expect(distribute_command(out)).not_to include('--token')
    end
  end

  describe 'AC_TEMP_DIR' do
    it 'aborts when missing' do
      _out, err, status = run_main(base_env.merge('AC_TEMP_DIR' => nil), stub_bin: stub_bin)
      expect(status.exitstatus).not_to eq(0)
      expect(err).to include('Missing AC_TEMP_DIR variable.')
    end

    it 'aborts when empty' do
      _out, err, status = run_main(base_env.merge('AC_TEMP_DIR' => ''), stub_bin: stub_bin)
      expect(status.exitstatus).not_to eq(0)
      expect(err).to include('Missing AC_TEMP_DIR variable.')
    end

    it 'installs the CLI into <AC_TEMP_DIR>/firebasetools' do
      out, _err, status = run_main(base_env, stub_bin: stub_bin)
      expect(status.exitstatus).to eq(0)
      expect(File).to exist(File.join(tmpdir, 'firebasetools', 'firebase'))
      expect(distribute_command(out)).to start_with("@@[command] #{tmpdir}/firebasetools/firebase ")
    end
  end

  describe 'AC_FIREBASE_VERSION' do
    it 'downloads latest when unset' do
      out, _err, status = run_main(base_env, stub_bin: stub_bin)
      expect(status.exitstatus).to eq(0)
      expect(download_command(out)).to match(%r{https://firebase\.tools/bin/(macos|linux)/latest\b})
    end

    it 'downloads latest when empty' do
      out, _err, status = run_main(base_env.merge('AC_FIREBASE_VERSION' => ''), stub_bin: stub_bin)
      expect(status.exitstatus).to eq(0)
      expect(download_command(out)).to match(%r{https://firebase\.tools/bin/(macos|linux)/latest\b})
    end

    it 'downloads the pinned version when set' do
      out, _err, status = run_main(base_env.merge('AC_FIREBASE_VERSION' => 'v11.11.0'), stub_bin: stub_bin)
      expect(status.exitstatus).to eq(0)
      expect(download_command(out)).to match(%r{https://firebase\.tools/bin/(macos|linux)/v11\.11\.0\b})
    end

    it 'makes the downloaded CLI executable' do
      out, _err, status = run_main(base_env, stub_bin: stub_bin)
      expect(status.exitstatus).to eq(0)
      expect(out).to include("@@[command] chmod +rx #{tmpdir}/firebasetools/firebase")
      expect(File).to be_executable(File.join(tmpdir, 'firebasetools', 'firebase'))
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe 'Distribute command composition' do
  let(:tmpdir)   { Dir.mktmpdir('firebase_cmd_test') }
  let(:stub_bin) { build_stub_bin(tmpdir) }
  let(:base_env) do
    {
      'AC_FIREBASE_APP_PATH' => '/tmp/MyApp.ipa',
      'AC_FIREBASE_APP_ID'   => '1:1234567890:ios:abcdef',
      'AC_FIREBASE_TOKEN'    => 'refresh-token',
      'AC_TEMP_DIR'          => tmpdir
    }
  end

  after { FileUtils.rm_rf(tmpdir) }

  describe 'optional inputs, omitted' do
    it 'builds a minimal command when every optional input is unset' do
      out, _err, status = run_main(base_env, stub_bin: stub_bin)
      expect(status.exitstatus).to eq(0)
      expect(distribute_command(out))
        .to eq("@@[command] #{tmpdir}/firebasetools/firebase appdistribution:distribute " \
               '"/tmp/MyApp.ipa" --app "1:1234567890:ios:abcdef" --token "refresh-token"')
    end

    it 'omits every optional flag when the inputs are empty strings' do
      env = base_env.merge(
        'AC_FIREBASE_GROUPS'             => '',
        'AC_FIREBASE_RELEASE_NOTES'      => '',
        'AC_FIREBASE_RELEASE_NOTES_PATH' => '',
        'AC_FIREBASE_EXTRA_PARAMETERS'   => ''
      )
      out, _err, status = run_main(env, stub_bin: stub_bin)
      expect(status.exitstatus).to eq(0)
      cmd = distribute_command(out)
      expect(cmd).not_to include('--groups')
      expect(cmd).not_to include('--release-notes')
      expect(cmd).not_to include('--release-notes-file')
    end
  end

  describe 'AC_FIREBASE_GROUPS' do
    it 'appends --groups when set' do
      out, _err, status = run_main(base_env.merge('AC_FIREBASE_GROUPS' => 'qa,beta'), stub_bin: stub_bin)
      expect(status.exitstatus).to eq(0)
      expect(distribute_command(out)).to include('--groups "qa,beta"')
    end
  end

  describe 'release notes' do
    it 'prefers --release-notes when the inline notes are set' do
      out, _err, status = run_main(base_env.merge('AC_FIREBASE_RELEASE_NOTES' => 'Bug fixes'), stub_bin: stub_bin)
      expect(status.exitstatus).to eq(0)
      expect(distribute_command(out)).to include('--release-notes "Bug fixes"')
    end

    it 'falls back to --release-notes-file when only the path is set' do
      env = base_env.merge('AC_FIREBASE_RELEASE_NOTES_PATH' => '/tmp/release-notes.txt')
      out, _err, status = run_main(env, stub_bin: stub_bin)
      expect(status.exitstatus).to eq(0)
      expect(distribute_command(out)).to include('--release-notes-file "/tmp/release-notes.txt"')
    end

    it 'ignores the path when the inline notes are also set' do
      env = base_env.merge(
        'AC_FIREBASE_RELEASE_NOTES'      => 'Bug fixes',
        'AC_FIREBASE_RELEASE_NOTES_PATH' => '/tmp/release-notes.txt'
      )
      out, _err, status = run_main(env, stub_bin: stub_bin)
      expect(status.exitstatus).to eq(0)
      cmd = distribute_command(out)
      expect(cmd).to include('--release-notes "Bug fixes"')
      expect(cmd).not_to include('--release-notes-file')
    end

    it 'emits neither flag when both are unset' do
      out, _err, status = run_main(base_env, stub_bin: stub_bin)
      expect(status.exitstatus).to eq(0)
      expect(distribute_command(out)).not_to include('--release-notes')
    end
  end

  describe 'AC_FIREBASE_EXTRA_PARAMETERS' do
    it 'appends the raw parameters at the end of the command' do
      out, _err, status = run_main(base_env.merge('AC_FIREBASE_EXTRA_PARAMETERS' => '--debug'), stub_bin: stub_bin)
      expect(status.exitstatus).to eq(0)
      expect(distribute_command(out)).to end_with(' --debug')
    end

    it 'keeps the extra parameters after every other flag' do
      env = base_env.merge('AC_FIREBASE_GROUPS' => 'qa', 'AC_FIREBASE_EXTRA_PARAMETERS' => '--debug')
      out, _err, status = run_main(env, stub_bin: stub_bin)
      expect(status.exitstatus).to eq(0)
      expect(distribute_command(out)).to end_with('--groups "qa" --debug')
    end
  end

  describe 'flag order' do
    it 'emits app path, --app, --token, --groups, --release-notes, extras in order' do
      env = base_env.merge(
        'AC_FIREBASE_GROUPS'           => 'qa',
        'AC_FIREBASE_RELEASE_NOTES'    => 'Notes',
        'AC_FIREBASE_EXTRA_PARAMETERS' => '--debug'
      )
      out, _err, status = run_main(env, stub_bin: stub_bin)
      expect(status.exitstatus).to eq(0)
      expect(distribute_command(out))
        .to eq("@@[command] #{tmpdir}/firebasetools/firebase appdistribution:distribute " \
               '"/tmp/MyApp.ipa" --app "1:1234567890:ios:abcdef" --token "refresh-token" ' \
               '--groups "qa" --release-notes "Notes" --debug')
    end
  end

  describe 'command output' do
    it 'prints the output of the firebase CLI' do
      out, _err, status = run_main(base_env, stub_bin: stub_bin)
      expect(status.exitstatus).to eq(0)
      expect(out).to include('STUB-firebase appdistribution:distribute')
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe 'Failure propagation' do
  let(:tmpdir)   { Dir.mktmpdir('firebase_fail_test') }
  let(:stub_bin) { build_stub_bin(tmpdir) }
  let(:base_env) do
    {
      'AC_FIREBASE_APP_PATH' => '/tmp/MyApp.apk',
      'AC_FIREBASE_APP_ID'   => '1:1234567890:android:abcdef',
      'AC_FIREBASE_TOKEN'    => 'refresh-token',
      'AC_TEMP_DIR'          => tmpdir
    }
  end

  after { FileUtils.rm_rf(tmpdir) }

  it 'fails the step when the CLI download fails' do
    _out, err, status = run_main(base_env.merge('STUB_CURL_EXIT' => '22'), stub_bin: stub_bin)
    expect(status.exitstatus).not_to eq(0)
    expect(err).to include('Command failed')
  end

  it 'does not reach the distribute command when the download fails' do
    out, _err, _status = run_main(base_env.merge('STUB_CURL_EXIT' => '22'), stub_bin: stub_bin)
    expect(out).not_to include('appdistribution:distribute')
  end

  it 'fails the step when the firebase CLI exits non-zero' do
    _out, err, status = run_main(base_env.merge('STUB_FIREBASE_EXIT' => '1'), stub_bin: stub_bin)
    expect(status.exitstatus).not_to eq(0)
    expect(err).to include('Command failed')
  end

  it 'surfaces the CLI output in the failure message' do
    _out, err, status = run_main(base_env.merge('STUB_FIREBASE_EXIT' => '1'), stub_bin: stub_bin)
    expect(status.exitstatus).not_to eq(0)
    expect(err).to include('STUB-firebase appdistribution:distribute')
  end
end

# ─── Coverage Report ──────────────────────────────────────────────────────────
def print_coverage_report
  return unless defined?(Coverage) && Coverage.running?

  result = begin
    Coverage.result(stop: false, clear: false)
  rescue ArgumentError
    Coverage.result
  end

  main_path = result.keys.find { |p| p&.end_with?('main.rb') }
  return puts("\nCoverage: main.rb not found in results") unless main_path

  # Fold in the counts collected from the `ruby main.rb` subprocesses so the
  # guarded top-level block is not reported as dead code.
  child     = subprocess_coverage
  data      = result[main_path].each_with_index.map do |count, idx|
    count.nil? ? nil : count + (child[idx] || 0)
  end
  lines     = data.each_with_index.reject { |c, _| c.nil? }
  total     = lines.size
  covered   = lines.count { |c, _| c.to_i > 0 }
  pct       = total.positive? ? (covered * 100.0 / total).round(1) : 100.0
  uncovered = lines.select { |c, _| c.to_i == 0 }.map { |_, i| i + 1 }

  color = pct == 100 ? "\e[32;1m" : pct >= 80 ? "\e[33m" : "\e[31m"
  bar_filled = (pct / 5).round
  bar = "\e[32m" + '█' * bar_filled + "\e[90m" + '░' * (20 - bar_filled) + "\e[0m"

  puts "\n\e[90m#{'═' * 72}\e[0m"
  puts '  Coverage Report'
  puts "\e[90m#{'─' * 72}\e[0m"
  puts "  main.rb  #{bar}  #{color}#{pct}%\e[0m  (#{covered}/#{total} lines)"
  if uncovered.any? && uncovered.size <= 20
    puts "  Uncovered lines: \e[90m#{uncovered.join(', ')}\e[0m"
  elsif uncovered.any?
    puts "  Uncovered lines: \e[90m#{uncovered.first(15).join(', ')} … (+#{uncovered.size - 15} more)\e[0m"
  end
  puts "  \e[90mMerged from the in-process function tests and the `ruby main.rb`"
  puts "  ENV validation subprocesses.\e[0m"
  puts "\e[90m#{'═' * 72}\e[0m"
end

# ─── Runner ───────────────────────────────────────────────────────────────────
if __FILE__ == $PROGRAM_NAME
  RSpec.configure do |config|
    config.add_formatter ReadableFormatter
    config.color        = true
    config.order        = :defined
  end

  exit_code = RSpec::Core::Runner.run(['--order', 'defined'])
  print_coverage_report
  FileUtils.rm_rf(COVERAGE_DIR)
  exit exit_code
end
