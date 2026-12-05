# Writes a cached page again. It asks the app for the path as a reader would,
# so the page cache keeps what the app renders now. A path that no longer
# renders leaves the cache as it is.
class RefillPageJob < ApplicationJob
  def perform(path)
    Rails.application.call(Rack::MockRequest.env_for(path))
  end
end
