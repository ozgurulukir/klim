# frozen_string_literal: true

require_relative "test_helper"

entrypoint = File.expand_path(__FILE__)

Dir.glob(File.join(__dir__, "*_test.rb")).each do |test_file|
  next if File.expand_path(test_file) == entrypoint

  require test_file
end
