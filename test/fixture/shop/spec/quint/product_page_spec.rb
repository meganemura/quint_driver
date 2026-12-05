# A draft example for spec/quint/product_page.qnt, from `quint_driver draft Product --page-cache`.
# Its first run fails; product_page.qnt says how to read the failure.
require "rails_helper"
require "quint_driver"
require_relative "product_page_driver"

RSpec.describe "The cached page of a Product, held to product_page.qnt" do
  qnt = Rails.root.join("spec/quint/product_page.qnt").to_s
  let(:driver) { ProductPageDriver.new }

  # The test environment caches no page and runs no job: the example turns
  # page caching on and keeps each job waiting, and puts both back.
  around do |example|
    was = [ ActionController::Base.perform_caching, ActionController::Base.page_cache_directory, ActiveJob::Base.queue_adapter ]
    ActionController::Base.perform_caching = true
    ActiveJob::Base.queue_adapter = :test
    example.run
  ensure
    ActionController::Base.perform_caching, ActionController::Base.page_cache_directory, ActiveJob::Base.queue_adapter = was
    driver.clean
  end

  # Each trace starts from an empty database.
  def rolled_back
    ActiveRecord::Base.transaction(requires_new: true, joinable: false) do
      yield
      raise ActiveRecord::Rollback
    end
  end

  # A Mismatch names what the code changed, which is what to write next, so
  # it comes before a step that raised, which asks for a guard.
  it "does what the spec says on every trace Quint writes" do
    failures = []
    QuintDriver::Quint.simulate(qnt, traces: 20, max_steps: 6, seed: "1") do |path|
      rolled_back { QuintDriver::Trace.replay(path, driver) }
    rescue QuintDriver::Mismatch, QuintDriver::StepRaised => failure
      failures << failure
    end
    raise failures.find { _1.is_a?(QuintDriver::Mismatch) } || failures.first if failures.any?
  end

  it "keeps each expectation on every path of up to 4 steps" do
    spec = QuintDriver::Spec.new(qnt)
    skip "write what you expect as a boolean val in product_page.qnt" if spec.expectations.empty?
    spec.expectations.each do |expectation|
      QuintDriver::Quint.verify(qnt, invariant: expectation, max_steps: 4, backend: "ruby") do |path|
        rolled_back { QuintDriver::Trace.replay(path, driver, spec:, invariants: [ expectation ]) }
      end
    end
  end
end
