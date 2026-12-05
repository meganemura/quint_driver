require_relative "boot"

require "rails"
require "active_model/railtie"
require "active_job/railtie"
require "active_record/railtie"
require "action_controller/railtie"
require "action_view/railtie"

Bundler.require(*Rails.groups)

# A shop: each product has a page that the shop caches for every reader, and
# a job that writes a cached page again.
module Shop
  class Application < Rails::Application
    config.load_defaults 8.1
  end
end
