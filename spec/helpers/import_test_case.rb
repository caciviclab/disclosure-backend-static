require 'open3'

TEST_DATABASE_NAME = 'disclosure-backend-test'

# Tables that `make do-import-spreadsheets` gives a serial primary key after
# loading them. The models need it, so the test schema has to add it too.
TABLES_WITH_SERIAL_ID = %w[candidates committees elections office_elections referendums].freeze

# Run a shell command; on failure, raise with the command and its output.
def run_test_setup_command(description, command)
  output, status = Open3.capture2e(command)
  return if status.success?

  raise "Test setup failed while #{description}.\n$ #{command}\n#{output}"
end

# Recreate the test database from dbschema/*.sql (the same schema files
# `make import` builds the real database from), load the NetFile CSVs in
# `path` with `make import-data`, and connect ActiveRecord to it.
def import_test_case(path)
  raise "Directory does not exist: #{path}" unless File.directory?(path)

  database_name = TEST_DATABASE_NAME

  run_test_setup_command(
    'recreating the test database',
    "env DATABASE_NAME=#{database_name} make recreatedb",
  )

  psql_args = Dir['dbschema/*.sql'].sort.map { |file| "-f #{file}" }
  TABLES_WITH_SERIAL_ID.each do |table|
    psql_args << %(-c 'ALTER TABLE "#{table}" ADD COLUMN id SERIAL PRIMARY KEY;')
  end
  # Also from `make do-import-spreadsheets`.
  psql_args << %(-c 'ALTER TABLE "office_elections" ALTER COLUMN title TYPE varchar(50);')
  run_test_setup_command(
    'creating tables from dbschema/*.sql',
    "psql --quiet -v ON_ERROR_STOP=1 --dbname #{database_name} #{psql_args.join(' ')}",
  )

  run_test_setup_command(
    "importing test case in #{path}",
    "env CSV_PATH=#{path} DATABASE_NAME=#{database_name} make import-data",
  )

  ActiveRecord::Base.establish_connection "postgresql:///#{database_name}"
end
