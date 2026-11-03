# frozen_string_literal: true

require "json"
require "net/http"

# What the integration jobs share: an in-memory stand-in for PH-Composer's credential store, and
# the browser's part of the consent through the web routes with a synthetic persona's dev session.
module LocalStack
  # PH-Composer's credential store stands in as a Hash; the job checks what it holds.
  class Store
    attr_reader :items

    def initialize
      @items = {}
    end

    def write(provider_id, connection_id, value)
      @items[[provider_id, connection_id]] = value.b
    end

    def read(provider_id, connection_id)
      @items[[provider_id, connection_id]]
    end

    def delete(provider_id, connection_id)
      !@items.delete([provider_id, connection_id]).nil?
    end
  end

  # The browser's part of the consent, through the web routes with a dev session.
  class Consent
    def initialize(origin, cookie, firm)
      @origin = origin
      @cookie = cookie
      @firm = firm
    end

    def call(launch_url)
      handle = URI(launch_url).path.delete_prefix("/connect/")
      csrf = get("/api/v1/session").fetch("csrf_token")
      view = get("/api/v1/broker/transactions/#{handle}")
      choice = view.fetch("choices").find { |item| item["organization"]["name"] == @firm && item["eligible"] }
      raise "the persona cannot choose #{@firm}" unless choice

      redirect = post("/api/v1/broker/transactions/#{handle}/confirm", csrf,
                      "organization_id" => choice["organization"]["id"],
                      "transaction_token" => view.fetch("transaction_token")).fetch("redirect_url")
      callback = URI(redirect)
      raise "the redirect is not the loopback callback" unless callback.host == "127.0.0.1" &&
                                                               callback.path == "/ph-elements/callback"

      Net::HTTP.start(callback.host, callback.port) { |http| http.get(callback.request_uri) }.code
    end

    # The connection IDs the persona's Account page lists.
    def listed
      get("/api/v1/account/connections").map { |item| item["id"] }
    end

    private

    def get(path)
      request = Net::HTTP::Get.new(path)
      send_request(request)
    end

    def post(path, csrf, body)
      request = Net::HTTP::Post.new(path)
      request["X-CSRF-Token"] = csrf
      request["Origin"] = @origin
      request["Content-Type"] = "application/json"
      request.body = JSON.generate(body)
      send_request(request)
    end

    def send_request(request)
      request["Cookie"] = @cookie
      uri = URI(@origin)
      response = Net::HTTP.start(uri.host, uri.port) { |http| http.request(request) }
      unless response.code.start_with?("2")
        raise "#{request.method} #{request.path.split('/')[3]} answered #{response.code}"
      end

      JSON.parse(response.body)
    end
  end
end
