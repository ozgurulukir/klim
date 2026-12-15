# frozen_string_literal: true

require "cgi"
require "kramdown"
require "kramdown-parser-gfm"

module AuditManager
  # Renders Markdown to safe HTML (headings, tables, lists, code blocks)
  # while neutralizing raw HTML elements and unsafe URL schemes (XSS protection).
  module MarkdownRenderer
    UNSAFE_URL_SCHEME = /\A\s*(?:javascript|vbscript|data):/i

    module_function

    def render(markdown_text)
      doc = Kramdown::Document.new(
        markdown_text.to_s,
        input: "GFM",
        hard_wrap: false,
        html_to_native: false,
        auto_ids: true
      )

      sanitize_tree!(doc.root)
      doc.to_html
    end

    def sanitize_tree!(element)
      return unless element.respond_to?(:children) && element.children

      element.children.map! do |child|
        if child.type == :html_element
          raw = child.options[:raw_text] || "<#{child.value}>"
          Kramdown::Element.new(:text, raw)
        else
          if child.type == :a || child.type == :img
            attr_key = child.type == :a ? "href" : "src"
            url = child.attr[attr_key].to_s
            child.attr[attr_key] = "#" if url.match?(UNSAFE_URL_SCHEME)
          end
          sanitize_tree!(child)
          child
        end
      end
    end
    private_class_method :sanitize_tree!
  end
end
