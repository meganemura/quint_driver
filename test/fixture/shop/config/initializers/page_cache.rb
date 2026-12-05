# The part of the actionpack-page_caching gem that the shop uses, so that the
# fixture needs no gem of its own. caches_page writes the body of a GET that
# answers 200 to a file under page_cache_directory, named after the request's
# path with .html, for the web server to serve without the app. expire_page
# removes that file.
module PageCache
  extend ActiveSupport::Concern

  included do
    class_attribute :page_cache_directory, default: ""
  end

  class_methods do
    def caches_page(*actions)
      after_action(:cache_page, only: actions)
    end

    def page_cache_path(path) = File.join(page_cache_directory.to_s, "#{path}.html")

    def expire_page(path)
      FileUtils.rm_f(page_cache_path(path))
    end
  end

  def cache_page
    return unless perform_caching && request.get? && response.status == 200

    file = self.class.page_cache_path(request.path)
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, response.body)
  end

  def expire_page(path) = self.class.expire_page(path)
end

ActiveSupport.on_load(:action_controller_base) { include PageCache }
