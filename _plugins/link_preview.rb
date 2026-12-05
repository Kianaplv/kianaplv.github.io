# frozen_string_literal: true

# Link previews for posts, like LinkedIn.
#
# For every post that has no image of its own (front matter `image`), this
# takes the external links in the post text, downloads that page while the
# site is being built, and reads its Open Graph tags (og:image, og:title,
# og:site_name). The result is stored as `link_preview` on the post:
#
#   post.link_preview.url / image / title / site / domain
#
# If the page can't be reached or has no og:image, the post simply gets no
# preview, and the post list shows the text without an image.
#
# Front matter options:
#   image: /assets/images/blog/x.jpg   -> use this image, no link preview
#   link_preview: false                -> never show a link preview
#   link_preview_url: "https://..."    -> preview this link instead of the first one

require "net/http"
require "uri"
require "cgi"

module LinkPreview
  TIMEOUT = 8
  MAX_REDIRECTS = 5
  MAX_BYTES = 1_000_000
  USER_AGENT = "Mozilla/5.0 (compatible; facebookexternalhit/1.1; +https://kianapahlevan.ir)"
  # Links that never make a useful preview.
  SKIP_HOSTS = /(^|\.)kianapahlevan\.(ir|com)$/i

  @cache = {}

  class << self
    def links(markdown, site_host)
      links = []
      markdown.scan(/\]\((https?:\/\/[^\s)]+)\)/) { |m| links << [Regexp.last_match.begin(0), m[0]] }
      markdown.scan(/(?<![(\[<"'=])\bhttps?:\/\/[^\s)\]>"']+/) { links << [Regexp.last_match.begin(0), Regexp.last_match[0]] }
      links.sort_by(&:first).map(&:last).map { |u| u.sub(/[.,;:!?]+\z/, "") }.uniq.select do |url|
        host = (URI.parse(url).host rescue nil)
        host && host !~ SKIP_HOSTS && host != site_host && !url.include?("linkedin.com/feed/hashtag")
      end
    end

    def fetch(url)
      return @cache[url] if @cache.key?(url)

      @cache[url] = begin
        html, final_url = get(url)
        html ? parse(html, final_url) : nil
      rescue StandardError => e
        Jekyll.logger.warn "LinkPreview:", "#{url} failed (#{e.class}: #{e.message})"
        nil
      end
    end

    private

    def get(url, redirects = 0)
      uri = URI.parse(url)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = TIMEOUT
      http.read_timeout = TIMEOUT
      req = Net::HTTP::Get.new(uri.request_uri, "User-Agent" => USER_AGENT, "Accept" => "text/html")
      res = http.request(req)
      case res
      when Net::HTTPRedirection
        return [nil, url] if redirects >= MAX_REDIRECTS || !res["location"]

        get(URI.join(url, res["location"]).to_s, redirects + 1)
      when Net::HTTPSuccess
        body = res.body.to_s[0, MAX_BYTES]
        body = body.force_encoding("UTF-8").scrub("")
        [body, url]
      else
        Jekyll.logger.warn "LinkPreview:", "#{url} returned HTTP #{res.code}"
        [nil, url]
      end
    end

    def meta(html, *names)
      names.each do |name|
        html.scan(/<meta\b[^>]*>/i).each do |tag|
          key = tag[/\b(?:property|name)\s*=\s*["']([^"']+)["']/i, 1]
          next unless key && key.casecmp?(name)

          value = tag[/\bcontent\s*=\s*"([^"]*)"/i, 1] || tag[/\bcontent\s*=\s*'([^']*)'/i, 1]
          return CGI.unescapeHTML(value.strip) if value && !value.strip.empty?
        end
      end
      nil
    end

    def parse(html, url)
      image = meta(html, "og:image", "og:image:url", "og:image:secure_url", "twitter:image", "twitter:image:src")
      return nil unless image

      image = URI.join(url, image).to_s rescue image
      title = meta(html, "og:title", "twitter:title") ||
              (html[/<title[^>]*>(.*?)<\/title>/im, 1]&.then { |t| CGI.unescapeHTML(t.strip) })
      domain = URI.parse(url).host.to_s.sub(/\Awww\./, "")
      {
        "url" => url,
        "image" => image,
        "title" => title,
        "site" => meta(html, "og:site_name") || domain,
        "domain" => domain,
      }
    end
  end

  class Generator < Jekyll::Generator
    safe true
    priority :low

    def generate(site)
      site_host = (URI.parse(site.config["url"].to_s).host rescue nil)
      site.posts.docs.each do |post|
        next if post.data["image"] || post.data["link_preview"] == false

        # The chosen link first, then every link in the post in order, until
        # one of them gives a preview.
        candidates = [post.data["link_preview_url"], *LinkPreview.links(post.content.to_s, site_host)].compact.uniq
        preview = candidates.lazy.map { |url| LinkPreview.fetch(url) }.find(&:itself)
        post.data["link_preview"] = preview if preview
      end
    end
  end
end
