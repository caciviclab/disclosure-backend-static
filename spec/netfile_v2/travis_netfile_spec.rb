# frozen_string_literal: true

require 'fileutils'
require 'open3'
require 'tmpdir'

# bin/travis-netfile decides what a Travis build does with NetFile and the
# saved sync store. Mode choice runs against throwaway git repositories; the
# steps run against stand-ins for aws, make and bundle that log their calls.
describe 'bin/travis-netfile' do
  watched = %w[netfile_v2/sync.rb netfile_v2/client.rb netfile_v2/store.rb netfile_v2/full_pull.rb
               bin/netfile-v2 bin/travis-netfile]

  let(:script) { File.expand_path('../../bin/travis-netfile', __dir__) }
  let(:watched_files) { watched }
  let(:dir) { Dir.mktmpdir('travis-netfile-spec') }
  let(:work) { File.join(dir, 'work') }
  let(:log) { File.join(dir, 'calls.log') }
  let(:store_url) { 's3://odca-data-cache/netfile-sync/nf_sync.dump' }

  after { FileUtils.remove_entry(dir) }

  def git(*args)
    env = { 'GIT_AUTHOR_NAME' => 'spec', 'GIT_AUTHOR_EMAIL' => 'spec@example.com',
            'GIT_COMMITTER_NAME' => 'spec', 'GIT_COMMITTER_EMAIL' => 'spec@example.com',
            'GIT_CONFIG_GLOBAL' => File::NULL, 'GIT_CONFIG_SYSTEM' => File::NULL }
    output, status = Open3.capture2e(env, 'git', *args, chdir: work)
    raise "git #{args.join(' ')}: #{output}" unless status.success?
  end

  # A repository like Travis's checkout: master on a remote, and a branch of
  # it that changes `changed` (or nothing).
  def repo(branch: 'master', changed: [])
    origin = File.join(dir, 'origin.git')
    FileUtils.mkdir_p([origin, File.join(work, 'bin'), File.join(work, 'netfile_v2')])
    Open3.capture2e('git', 'init', '--bare', '-q', origin)
    FileUtils.cp(script, File.join(work, 'bin/travis-netfile'))
    (%w[netfile_v2/loader.rb] + watched_files).uniq.each do |path|
      File.write(File.join(work, path), "# #{path}\n") unless File.exist?(File.join(work, path))
    end
    git('init', '-q')
    git('checkout', '-q', '-b', 'master')
    git('add', '.')
    git('commit', '-q', '-m', 'master')
    git('remote', 'add', 'origin', "file://#{origin}")
    git('push', '-q', 'origin', 'master')
    return if branch == 'master' && changed.empty?

    git('checkout', '-q', '-b', branch) unless branch == 'master'
    changed.each { |path| File.write(File.join(work, path), "# changed\n", mode: 'a') }
    git('commit', '-q', '-am', 'branch') unless changed.empty?
  end

  def stub(name, body)
    FileUtils.mkdir_p(File.join(dir, 'stubs'))
    path = File.join(dir, 'stubs', name)
    File.write(path, "#!/bin/bash\n#{body}\n")
    FileUtils.chmod(0o755, path)
  end

  # aws: FAKE_AWS_DOWNLOAD is ok, missing or denied; FAKE_AWS_UPLOAD=fail fails uploads.
  # bundle: `sync` writes the file named by --save, and FAKE_SYNC=fail makes it fail.
  def stub_tools
    stub('aws', <<~'BASH')
      echo "aws $*" >> "$CALLS_LOG"
      src="${@: -2:1}"; dst="${@: -1}"
      if [[ "$src" == s3://* ]]; then
        case "${FAKE_AWS_DOWNLOAD:-ok}" in
          ok) echo dump > "$dst" ;;
          missing) echo 'fatal error: An error occurred (404) when calling the HeadObject operation: Key "x" does not exist' >&2; exit 1 ;;
          denied) echo 'fatal error: An error occurred (403) when calling the HeadObject operation: Forbidden' >&2; exit 1 ;;
        esac
      else
        [ "${FAKE_AWS_UPLOAD:-ok}" = fail ] && { echo 'upload failed' >&2; exit 1; }
        exit 0
      fi
    BASH
    stub('make', 'echo "make $*" >> "$CALLS_LOG"')
    stub('bundle', <<~'BASH')
      echo "bundle $* [subscription=${NETFILE_SYNC_SUBSCRIPTION:-}]" >> "$CALLS_LOG"
      if [ "$4" = sync ] && [ "$5" = --save ]; then
        echo saved > "$6"
        [ "${FAKE_SYNC:-ok}" = fail ] && exit 1
      fi
      exit 0
    BASH
  end

  def run(*args, env: {}, stubs: false)
    stub_tools if stubs
    path = stubs ? "#{File.join(dir, 'stubs')}:#{ENV.fetch('PATH')}" : ENV.fetch('PATH')
    base = { 'PATH' => path, 'HOME' => dir, 'TMPDIR' => dir, 'CALLS_LOG' => log,
             'GIT_CONFIG_GLOBAL' => File::NULL, 'GIT_CONFIG_SYSTEM' => File::NULL }
    output, status = Open3.capture2e(base.merge(env), File.join(work, 'bin/travis-netfile'), *args,
                                     unsetenv_others: true, chdir: work)
    [output, status]
  end

  def mode(env)
    output, status = run('mode', env: env)
    expect(status).to be_success, output
    output.strip
  end

  def calls
    File.exist?(log) ? File.readlines(log, chomp: true) : []
  end

  def master(event: 'push', **extra)
    { 'TRAVIS_BRANCH' => 'master', 'TRAVIS_EVENT_TYPE' => event }.merge(extra)
  end

  def branch_env(name, event: 'push', **extra)
    env = { 'TRAVIS_BRANCH' => event == 'pull_request' ? 'master' : name, 'TRAVIS_EVENT_TYPE' => event }
    env['TRAVIS_PULL_REQUEST_BRANCH'] = name if event == 'pull_request'
    env.merge(extra)
  end

  describe 'choosing a mode' do
    it 'makes master builds that are not pull requests the writer' do
      repo
      %w[push cron api].each do |event|
        expect(mode(master(event: event, 'V2_STORE_URL' => store_url))).to eq('writer')
      end
    end

    it 'does a full pull when there is no store to keep' do
      repo
      expect(mode(master)).to eq('full')
    end

    it 'does a full pull when asked to, even on master' do
      repo
      expect(mode(master('V2_STORE_URL' => store_url, 'V2_MODE' => 'full'))).to eq('full')
    end

    it 'makes a branch that leaves the NetFile code alone a reader' do
      repo(branch: 'feature', changed: ['netfile_v2/loader.rb'])
      expect(mode(branch_env('feature', 'V2_STORE_URL' => store_url))).to eq('reader')
    end

    it 'treats a pull request build, whose TRAVIS_BRANCH is master, as a reader and not the writer' do
      repo(branch: 'feature', changed: ['netfile_v2/loader.rb'])
      expect(mode(branch_env('feature', event: 'pull_request', 'V2_STORE_URL' => store_url))).to eq('reader')
    end

    it 'does a full pull on a branch when there is no store to read' do
      repo(branch: 'feature')
      expect(mode(branch_env('feature'))).to eq('full')
    end

    watched.each do |path|
      it "makes a branch that changes #{path} an isolated build, with or without a store" do
        repo(branch: 'feature', changed: [path])
        expect(mode(branch_env('feature', 'V2_STORE_URL' => store_url))).to eq('isolated')
        expect(mode(branch_env('feature', event: 'pull_request'))).to eq('isolated')
      end
    end

    it 'lets NETFILE_BUILD_MODE decide, and refuses a mode it does not know' do
      repo
      expect(mode(master('NETFILE_BUILD_MODE' => 'reader'))).to eq('reader')
      output, status = run('mode', env: master('NETFILE_BUILD_MODE' => 'sync'))
      expect(status).not_to be_success
      expect(output).to include('NETFILE_BUILD_MODE must be')
    end
  end

  describe 'subscription names' do
    def name(mode, env)
      output, status = run('subscription', mode, env: env)
      expect(status).to be_success, output
      output.strip
    end

    it 'gives master its own fixed name' do
      repo
      expect(name('writer', master)).to eq('disclosure-backend-static-travis-master')
    end

    it 'gives a branch a name of its own that does not spell the branch, shared by its push and pull request builds' do
      repo
      push = name('isolated', branch_env('secret-feature-name'))
      pull = name('isolated', branch_env('secret-feature-name', event: 'pull_request'))
      other = name('isolated', branch_env('another-branch'))

      expect(push).to match(/\Adisclosure-backend-static-travis-\h{8}\z/)
      expect(push).to eq(pull)
      expect(push).not_to eq(other)
      expect(push).not_to include('secret')
      expect(push).not_to eq(name('writer', master))
    end

    it 'does not give a writer on a branch the name master syncs under' do
      repo
      expect(name('writer', branch_env('feature'))).not_to eq('disclosure-backend-static-travis-master')
    end
  end

  describe 'downloading' do
    let(:writer_env) { master('V2_STORE_URL' => store_url) }

    before { repo }

    it 'refuses a V2_STORE_URL that is not an S3 object before doing anything else' do
      output, status = run('download', env: master('V2_STORE_URL' => 'https://example.com/nf_sync.dump'),
                                       stubs: true)

      expect(status).not_to be_success
      expect(output).to include('must look like s3://')
      expect(calls).to be_empty
    end

    it 'as the writer: restores, syncs, saves the store, uploads it, then imports' do
      output, status = run('download', env: writer_env, stubs: true)

      expect(status).to be_success, output
      expect(calls).to eq([
        "aws s3 cp --only-show-errors #{store_url} #{dir}/travis-netfile/nf_sync.dump",
        "bundle exec ruby bin/netfile-v2 restore-store #{dir}/travis-netfile/nf_sync.dump [subscription=disclosure-backend-static-travis-master]",
        'make download-spreadsheets',
        "bundle exec ruby bin/netfile-v2 sync --save #{dir}/travis-netfile/nf_sync.dump [subscription=disclosure-backend-static-travis-master]",
        "aws s3 cp --only-show-errors #{dir}/travis-netfile/nf_sync.dump #{store_url}",
        'make import V2_MODE=sync'
      ])
    end

    it 'as the writer, starts from an empty store when none was saved' do
      output, status = run('download', env: writer_env.merge('FAKE_AWS_DOWNLOAD' => 'missing'), stubs: true)

      expect(status).to be_success, output
      expect(calls.grep(/restore-store/)).to be_empty
      expect(calls.grep(/sync --save/).length).to eq(1)
      expect(calls.grep(%r{aws s3 cp .* #{Regexp.escape(store_url)}\z}).length).to eq(1)
    end

    it 'as the writer, stops when the saved store cannot be fetched for any other reason' do
      output, status = run('download', env: writer_env.merge('FAKE_AWS_DOWNLOAD' => 'denied'), stubs: true)

      expect(status).not_to be_success
      expect(output).to include('could not fetch the saved store')
      expect(calls.grep(/netfile-v2 sync/)).to be_empty
    end

    it 'as the writer, uploads the store even when the sync fails, and fails the build' do
      output, status = run('download', env: writer_env.merge('FAKE_SYNC' => 'fail'), stubs: true)

      expect(status).not_to be_success, output
      expect(calls.grep(%r{aws s3 cp .* #{Regexp.escape(store_url)}\z}).length).to eq(1)
      expect(calls).not_to include('make import V2_MODE=sync')
    end

    it 'as the writer, fails the build when the upload fails' do
      output, status = run('download', env: writer_env.merge('FAKE_AWS_UPLOAD' => 'fail'), stubs: true)

      expect(status).not_to be_success
      expect(output).to include('could not upload the store')
      expect(calls).not_to include('make import V2_MODE=sync')
    end

    it 'as a reader: restores and imports without calling NetFile or uploading anything' do
      git('checkout', '-q', '-b', 'feature')
      output, status = run('download', env: branch_env('feature', 'V2_STORE_URL' => store_url), stubs: true)

      expect(status).to be_success, output
      expect(calls.grep(/netfile-v2 sync/)).to be_empty
      expect(calls.grep(%r{aws s3 cp .* #{Regexp.escape(store_url)}\z})).to be_empty
      expect(calls.last).to eq('make import V2_MODE=sync')
    end

    it 'as a reader with no saved store, falls back to a full pull' do
      git('checkout', '-q', '-b', 'feature')
      output, status = run('download', env: branch_env('feature', 'V2_STORE_URL' => store_url,
                                                                   'FAKE_AWS_DOWNLOAD' => 'missing'), stubs: true)

      expect(status).to be_success, output
      expect(calls).to eq(['aws s3 cp --only-show-errors ' \
                           "#{store_url} #{dir}/travis-netfile/nf_sync.dump",
                           'make download -j2 V2_MODE=full', 'make import V2_MODE=full'])
    end

    it 'as an isolated build: syncs into an empty store under the branch name, with no S3 involved' do
      git('checkout', '-q', '-b', 'feature')
      File.write(File.join(work, 'netfile_v2/sync.rb'), "# changed\n", mode: 'a')
      git('commit', '-q', '-am', 'change sync')
      env = branch_env('feature', event: 'pull_request')
      output, status = run('download', env: env, stubs: true)

      expect(status).to be_success, output
      subscription, = run('subscription', 'isolated', env: env)
      expect(calls).to eq(['make download-spreadsheets',
                           "bundle exec ruby bin/netfile-v2 sync [subscription=#{subscription.strip}]",
                           'make import V2_MODE=sync'])
    end

    it 'cancels the isolated build\'s subscription afterwards, and does nothing after other builds' do
      git('checkout', '-q', '-b', 'feature')
      File.write(File.join(work, 'netfile_v2/client.rb'), "# changed\n", mode: 'a')
      git('commit', '-q', '-am', 'change client')
      env = branch_env('feature')
      run('download', env: env, stubs: true)
      File.delete(log)
      output, status = run('cleanup', env: env, stubs: true)

      expect(status).to be_success, output
      expect(calls.length).to eq(1)
      expect(calls.first).to match(/bundle exec ruby bin\/netfile-v2 sync --reset \[subscription=disclosure-backend-static-travis-\h{8}\]/)

      File.delete(log)
      FileUtils.rm_rf(File.join(dir, 'travis-netfile'))
      run('download', env: writer_env, stubs: true)
      File.delete(log)
      run('cleanup', env: writer_env, stubs: true)
      expect(calls).to be_empty
    end
  end
end
