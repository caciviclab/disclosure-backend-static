# frozen_string_literal: true

require 'fileutils'
require_relative 'store'

module NetfileV2
  # Runs the repo's process.rb against the V2 database without touching the
  # tracked build/ directory.
  #
  # process.rb and environment.rb hardcode the database name and the output
  # directory. Rather than edit them for a prototype, this loads environment.rb,
  # points ActiveRecord at the other database, and evaluates process.rb as if
  # it lived in the output directory (it writes to "build" next to itself).
  # Adopting V2 for real would replace this with a DATABASE_NAME override in
  # environment.rb.
  module Processor
    ROOT = File.expand_path('..', __dir__)
    OUTPUT = File.join(ROOT, '.local', 'netfile-v2')

    def self.run(database: Store.database_name, output: OUTPUT)
      Dir.chdir(ROOT)
      require File.join(ROOT, 'environment')
      ActiveRecord::Base.establish_connection("postgresql:///#{database}")
      ActiveRecord::Base.connection.execute('DELETE FROM calculations')
      FileUtils.rm_rf(File.join(output, 'build'))
      FileUtils.mkdir_p(output)
      source = File.read(File.join(ROOT, 'process.rb')).sub(%r{^require_relative '\./environment\.rb'\n}, '')
      TOPLEVEL_BINDING.eval(source, File.join(output, 'process.rb'))
      warn "process: #{database} -> #{File.join(output, 'build')}"
    end
  end
end
