# frozen_string_literal: true

# Unit tests for main.rb.
# Run with: ruby test/test_main.rb

require 'coverage'
Coverage.start(lines: true)

require 'rspec/autorun'
require 'open3'
require 'tmpdir'
require 'rbconfig'

MAIN_RB = File.expand_path('../main.rb', __dir__)
require MAIN_RB

# Prints one line per example, grouped by describe/context, plus a summary.
class ReadableFormatter
  RSpec::Core::Formatters.register self, :example_group_started, :example_group_finished,
                                   :example_passed, :example_failed, :example_pending,
                                   :dump_failures, :dump_summary

  def initialize(output)
    @output = output
    @depth = 0
  end

  def example_group_started(notification)
    @output.puts if @depth.zero?
    @output.puts "#{indent}#{notification.group.description}"
    @depth += 1
  end

  def example_group_finished(_notification)
    @depth -= 1
  end

  def example_passed(notification)
    @output.puts "#{indent}[PASS] #{notification.example.description}"
  end

  def example_failed(notification)
    @output.puts "#{indent}[FAIL] #{notification.example.description}"
  end

  def example_pending(notification)
    @output.puts "#{indent}[SKIP] #{notification.example.description}"
  end

  def dump_failures(notification)
    return if notification.failed_examples.empty?

    @output.puts "\nFailures:"
    notification.failed_examples.each_with_index do |example, index|
      @output.puts "\n  #{index + 1}) #{example.full_description}"
      @output.puts "     #{example.exception.class}: #{example.exception.message}".gsub("\n", "\n     ")
      location = example.exception.backtrace&.find { |l| l.include?(__dir__) || l.include?(MAIN_RB) }
      @output.puts "     # #{location}" if location
    end
  end

  def dump_summary(summary)
    @output.puts "\n#{summary.example_count} examples, #{summary.failure_count} failures, " \
                 "#{summary.pending_count} pending (#{summary.formatted_duration})"
  end

  private

  def indent
    '  ' * @depth
  end
end

RSpec.configure do |config|
  config.formatter = ReadableFormatter
  config.color = false
end

# Replaces the backtick call inside run_command so no real command is executed.
# $CHILD_STATUS is set by running /usr/bin/true or /usr/bin/false, which are
# not part of the Firebase toolchain. Returns an array of every command seen.
def stub_backtick(output: '', success: true)
  commands = []
  allow(self).to receive(:`) do |command|
    commands << command
    system(success ? 'true' : 'false')
    output
  end
  commands
end

RSpec.describe 'main.rb' do
  around do |example|
    saved_env = ENV.to_h
    example.run
  ensure
    ENV.replace(saved_env)
  end

  describe '#get_env_variable' do
    it 'returns the value when the variable is set' do
      ENV['AC_TEST_KEY'] = 'value'
      expect(get_env_variable('AC_TEST_KEY')).to eq('value')
    end

    it 'returns nil when the variable is missing' do
      ENV.delete('AC_TEST_KEY')
      expect(get_env_variable('AC_TEST_KEY')).to be_nil
    end

    it 'returns nil when the variable is empty' do
      ENV['AC_TEST_KEY'] = ''
      expect(get_env_variable('AC_TEST_KEY')).to be_nil
    end

    it 'raises ArgumentError with context for a nil key' do
      expect { get_env_variable(nil) }
        .to raise_error(ArgumentError, /get_env_variable: expected a non-empty key, got nil/)
    end

    it 'raises ArgumentError with context for an empty key' do
      expect { get_env_variable('') }
        .to raise_error(ArgumentError, /get_env_variable: expected a non-empty key, got ""/)
    end
  end

  describe '#run_command' do
    it 'passes the composed command to the shell, prints it and returns the output' do
      commands = stub_backtick(output: "done\n")
      result = nil
      expect { result = run_command('chmod +rx /tmp/firebasetools/firebase') }
        .to output("@@[command] chmod +rx /tmp/firebasetools/firebase\n").to_stdout
      expect(commands).to eq(['chmod +rx /tmp/firebasetools/firebase'])
      expect(result).to eq("done\n")
    end

    it 'raises with the command output when the command fails' do
      stub_backtick(output: 'boom', success: false)
      expect do
        expect { run_command('firebase appdistribution:distribute') }
          .to raise_error(RuntimeError, /Command failed. Check logs for details.*boom/m)
      end.to output.to_stdout
    end

    it 'raises ArgumentError with context for a nil command' do
      commands = stub_backtick
      expect { run_command(nil) }
        .to raise_error(ArgumentError, /run_command: expected a non-empty command, got nil/)
      expect(commands).to be_empty
    end

    it 'raises ArgumentError with context for an empty command' do
      commands = stub_backtick
      expect { run_command('  ') }
        .to raise_error(ArgumentError, /run_command: expected a non-empty command, got "  "/)
      expect(commands).to be_empty
    end
  end

  describe '#install_firebase' do
    let(:tmpdir) { Dir.mktmpdir }
    let(:install_path) { File.join(tmpdir, 'firebasetools') }
    let(:commands) { [] }

    after { FileUtils.rm_rf(tmpdir) }

    before do
      stub_const('OS', Module.new { def self.mac? = true })
      allow(self).to receive(:run_command) { |cmd| commands << cmd }
    end

    it 'downloads the requested version into the install path and makes it executable' do
      ENV['AC_FIREBASE_VERSION'] = 'v13.0.0'
      install_firebase(install_path)
      expect(commands).to eq([
                               "curl -L https://firebase.tools/bin/macos/v13.0.0 -o #{install_path}/firebase",
                               "chmod +rx #{install_path}/firebase"
                             ])
      expect(File.directory?(install_path)).to be(true)
    end

    it 'uses the linux binary when not running on macOS' do
      stub_const('OS', Module.new { def self.mac? = false })
      ENV['AC_FIREBASE_VERSION'] = 'v13.0.0'
      install_firebase(install_path)
      expect(commands.first).to eq("curl -L https://firebase.tools/bin/linux/v13.0.0 -o #{install_path}/firebase")
    end

    it 'reuses an existing install directory' do
      FileUtils.mkdir_p(install_path)
      expect(FileUtils).not_to receive(:mkdir_p)
      install_firebase(install_path)
      expect(commands.size).to eq(2)
    end

    it 'raises ArgumentError with context for a nil path' do
      expect { install_firebase(nil) }
        .to raise_error(ArgumentError, /install_firebase: expected a non-empty install path, got nil/)
      expect(commands).to be_empty
    end

    it 'raises ArgumentError with context for an empty path' do
      expect { install_firebase('') }
        .to raise_error(ArgumentError, /install_firebase: expected a non-empty install path, got ""/)
      expect(commands).to be_empty
    end

    it 'propagates a failed download' do
      allow(self).to receive(:run_command).and_raise(RuntimeError, 'Command failed. Check logs for details')
      expect { install_firebase(install_path) }.to raise_error(RuntimeError, /Command failed/)
    end
  end

  # AC_FIREBASE_VERSION is optional in main.rb: a missing or empty value falls
  # back to 'latest' rather than aborting, so these tests assert that fallback.
  describe 'AC_FIREBASE_VERSION validation' do
    let(:tmpdir) { Dir.mktmpdir }
    let(:commands) { [] }

    after { FileUtils.rm_rf(tmpdir) }

    before do
      stub_const('OS', Module.new { def self.mac? = true })
      allow(self).to receive(:run_command) { |cmd| commands << cmd }
    end

    it 'falls back to latest when AC_FIREBASE_VERSION is missing' do
      ENV.delete('AC_FIREBASE_VERSION')
      install_firebase(tmpdir)
      expect(commands.first).to eq("curl -L https://firebase.tools/bin/macos/latest -o #{tmpdir}/firebase")
    end

    it 'falls back to latest when AC_FIREBASE_VERSION is empty' do
      ENV['AC_FIREBASE_VERSION'] = ''
      install_firebase(tmpdir)
      expect(commands.first).to eq("curl -L https://firebase.tools/bin/macos/latest -o #{tmpdir}/firebase")
    end
  end

  describe 'script entry point' do
    it 'does not run the step when main.rb is required' do
      # Reaching this example at all means `require MAIN_RB` above did not raise
      # 'Build path is empty' from the guarded top-level code.
      expect(defined?(install_firebase)).to eq('method')
    end

    it 'still runs the step when main.rb is executed directly' do
      env = ENV.to_h.keys.grep(/\A(AC_|GOOGLE_APPLICATION_CREDENTIALS\z)/).to_h { |k| [k, nil] }
      _stdout, stderr, status = Open3.capture3(env, "#{RbConfig.ruby} #{MAIN_RB}")
      expect(status.success?).to be(false)
      expect(stderr).to include('Build path is empty')
    end
  end
end

# Print the coverage report after all examples have run.
RSpec.configure do |config|
  config.after(:suite) do
    lines = Coverage.result.fetch(MAIN_RB, {})[:lines] || []
    relevant = lines.compact
    covered = relevant.count(&:positive?)
    percent = relevant.empty? ? 0.0 : (covered * 100.0 / relevant.size)
    puts "\nCoverage report"
    puts format('  main.rb: %<covered>d / %<total>d lines (%<percent>.1f%%)',
                covered: covered, total: relevant.size, percent: percent)
    puts '  (top-level script body is exercised via subprocess and is not counted here)'
  end
end
