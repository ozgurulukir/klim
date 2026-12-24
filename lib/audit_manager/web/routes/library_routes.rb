# frozen_string_literal: true

require "uri"

module AuditManager
  module Web
    module Routes
      module Library
        def self.registered(app)
          app.get "/prompts" do
            @page_title = t("ui.prompts.title")
            @filter_query = params["q"].to_s.strip
            @prompts_total = prompt_store.all
            @prompts =
              if @filter_query.empty?
                @prompts_total
              else
                # Plain downcase breaks Turkish dotted/dotless I: "İ".downcase
                # becomes "i\u0307" and "ı" stays dotless, so fold both to "i"
                # on query and haystack alike. Scrub first: a field carrying
                # invalid UTF-8 would raise ArgumentError from downcase.
                fold = lambda do |text|
                  AuditManager::TextNormalizer.to_utf8(text).downcase.gsub("i\u0307", "i").gsub("ı", "i")
                end
                needle = fold.call(@filter_query)
                @prompts_total.select do |pr|
                  %w[title id description content].any? { |field| fold.call(pr[field]).include?(needle) }
                end
              end
            @notice = params["notice"]
            @error = params["error"]
            erb :prompts
          end

          app.get "/prompts/new" do
            @page_title = t("ui.prompts.new_title")
            @creating = true
            @agents = AgentRegistry.all_with_status
            @prefill_intent = params["intent"].to_s.strip
            @prompt = { "id" => "", "title" => "", "description" => "", "content" => "" }
            @error = nil
            erb :prompt_form
          end

          app.post "/prompts" do
            saved = prompt_store.save(params, creating: true)
            redirect "/prompts?notice=#{URI.encode_www_form_component(t("ui.prompts.notice_created", title: saved["title"]))}"
          rescue AuditManager::ValidationError => e
            @page_title = t("ui.prompts.new_title")
            @creating = true
            # Re-rendered forms need the same helpers as the GET paths, or the
            # AI-draft card renders with agents: nil.
            @agents = AgentRegistry.all_with_status
            @prefill_intent = params["intent"].to_s.strip
            @prompt = {
              "id" => params["id"].to_s,
              "title" => params["title"].to_s,
              "description" => params["description"].to_s,
              "content" => params["content"].to_s
            }
            @error = e.message
            status 422
            erb :prompt_form
          end

          app.get "/prompts/:id/edit" do
            @prompt = prompt_store.find(params["id"])
            halt 404, t("ui.errors.prompt_not_found") unless @prompt

            @page_title = t("ui.prompts.edit_title", title: @prompt["title"])
            @creating = false
            @error = nil
            erb :prompt_form
          end

          app.post "/prompts/:id" do
            existing = prompt_store.find(params["id"])
            halt 404, t("ui.errors.prompt_not_found") unless existing

            begin
              merged = params.merge("id" => existing["id"])
              saved = prompt_store.save(merged, creating: false)
              redirect "/prompts?notice=#{URI.encode_www_form_component(t("ui.prompts.notice_updated", title: saved["title"]))}"
            rescue AuditManager::ValidationError => e
              @page_title = t("ui.prompts.edit_title", title: existing["title"])
              @creating = false
              @agents = AgentRegistry.all_with_status
              @prefill_intent = params["intent"].to_s.strip
              @prompt = {
                "id" => existing["id"],
                "title" => params["title"].to_s,
                "description" => params["description"].to_s,
                "content" => params["content"].to_s
              }
              @error = e.message
              status 422
              erb :prompt_form
            end
          end

          app.post "/prompts/:id/delete" do
            deleted = begin
              prompt_store.delete(params["id"])
            rescue AuditManager::ValidationError
              false
            end
            halt 404, t("ui.errors.prompt_not_found") unless deleted

            redirect "/prompts?notice=#{URI.encode_www_form_component(t("ui.prompts.notice_deleted", id: params["id"]))}"
          end

          app.get "/api/prompts" do
            json_response(prompt_store.all)
          end

          app.get "/scripts" do
            @page_title = t("ui.scripts.title")
            @notice = params["notice"]
            @error = params["error"]
            begin
              @scripts = script_store.all
            rescue SystemCallError => e
              @scripts = []
              @error = LogSanitizer.sanitize_message(e.message)
            end
            @jobs = job_store.all
            erb :scripts
          end

          app.get "/scripts/new" do
            @page_title = t("ui.scripts.new_title")
            @creating = true
            @agents = AgentRegistry.all_with_status
            @prefill_intent = params["intent"].to_s.strip
            @templates = script_store.templates
            @script = { "name" => "", "content" => @templates["agy_readonly"] }
            @error = nil
            erb :script_form
          end

          app.post "/scripts" do
            saved = script_store.save(params["name"].to_s.strip, params["content"], creating: true)
            redirect "/scripts?notice=#{URI.encode_www_form_component(t("ui.scripts.notice_created", name: saved["filename"]))}"
          rescue AuditManager::ValidationError => e
            @page_title = t("ui.scripts.new_title")
            @creating = true
            @agents = AgentRegistry.all_with_status
            @prefill_intent = params["intent"].to_s.strip
            @templates = script_store.templates
            @script = { "name" => params["name"].to_s, "content" => params["content"].to_s }
            @error = e.message
            status 422
            erb :script_form
          end

          app.get "/scripts/:name/edit" do
            begin
              @script = script_store.find(params["name"])
            rescue AuditManager::ValidationError
              @script = nil
            end
            halt 404, t("ui.errors.script_not_found") unless @script

            @page_title = t("ui.scripts.edit_title", name: @script["filename"] || "#{@script["name"]}#{config.default_script_ext}")
            @creating = false
            @templates = script_store.templates
            @error = nil
            erb :script_form
          end

          app.post "/scripts/:name" do
            existing = begin
              script_store.find(params["name"])
            rescue AuditManager::ValidationError
              nil
            end
            halt 404, t("ui.errors.script_not_found") unless existing

            begin
              saved = script_store.save(existing["name"], params["content"], creating: false)
              redirect "/scripts?notice=#{URI.encode_www_form_component(t("ui.scripts.notice_updated", name: saved["filename"]))}"
            rescue AuditManager::ValidationError => e
              @page_title = t("ui.scripts.edit_title", name: existing["filename"] || "#{existing["name"]}#{config.default_script_ext}")
              @creating = false
              @agents = AgentRegistry.all_with_status
              @prefill_intent = params["intent"].to_s.strip
              @templates = script_store.templates
              @script = { "name" => existing["name"], "filename" => existing["filename"], "content" => params["content"].to_s }
              @error = e.message
              status 422
              erb :script_form
            end
          end

          app.post "/scripts/:name/delete" do
            deleted = begin
              script_store.delete(params["name"])
            rescue AuditManager::ValidationError
              false
            end
            halt 404, t("ui.errors.script_not_found") unless deleted

            redirect "/scripts?notice=#{URI.encode_www_form_component(t("ui.scripts.notice_deleted", name: "#{params["name"]}#{config.default_script_ext}"))}"
          end
        end
      end
    end
  end
end
