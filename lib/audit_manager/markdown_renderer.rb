# frozen_string_literal: true

require "cgi"
require "kramdown"
require "kramdown-parser-gfm"

module AuditManager
  # Renders Markdown to safe HTML (headings, tables, lists, code blocks).
  #
  # Kramdown deliberately passes raw HTML/IAL attributes through unchanged,
  # so the parsed tree is rewritten before conversion: raw/comment nodes
  # become inert text, HTML elements are unwrapped to their text children,
  # and only a small allowlist of attributes and URL schemes survives.
  module MarkdownRenderer
    ALLOWED_URL_SCHEMES = %w[http https mailto].freeze
    # Named HTML5 entities that can hide a scheme separator or whitespace.
    # CGI.unescapeHTML decodes numeric entities but not these named ones.
    NAMED_URL_ENTITIES = {
      "colon" => ":",
      "tab" => "\t",
      "newline" => "\n",
      "sol" => "/",
      "bsol" => "\\"
    }.freeze
    NAMED_URL_ENTITY_PATTERN = /&(colon|tab|newline|sol|bsol);/i.freeze
    COMMON_ATTRS = %w[id class title].freeze
    ALLOWED_ATTRS = {
      a: %w[href].freeze,
      img: %w[src alt width height].freeze,
      td: %w[align].freeze,
      th: %w[align].freeze,
      ol: %w[start].freeze,
      input: %w[type checked disabled].freeze,
      blockquote: %w[cite].freeze
    }.freeze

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
      return unless element.respond_to?(:children=)

      sanitized = []
      (element.children || []).each do |child|
        case child.type
        when :raw, :xml_comment, :xml_pi, :comment
          # Raw blocks/inline passthrough ({::nomarkdown}, comments) must
          # never emit markup; keep the text so content is not lost.
          sanitized << Kramdown::Element.new(:text, child.value.to_s)
        when :html_element
          if checkbox_input?(child)
            sanitize_attrs!(child)
            sanitize_tree!(child)
            sanitized << child
          else
            # An HTML element is unwrapped to its children: its attributes
            # are dropped and its text survives (e.g. <b>bold</b> -> bold).
            sanitize_tree!(child)
            sanitized.concat(child.children || [])
          end
        else
          sanitize_attrs!(child)
          sanitize_tree!(child)
          sanitized << child
        end
      end
      element.children = sanitized
    end
    private_class_method :sanitize_tree!

    def sanitize_attrs!(element)
      # IAL attributes ({: onclick=...}) are merged by the converter after
      # parsing, so they have to be removed at the AST stage as well.
      element.options.delete(:ial)
      # For raw HTML elements the tag name (value), not the kramdown node
      # type, decides which attributes are allowed (e.g. task checkboxes).
      allowed = COMMON_ATTRS + ALLOWED_ATTRS.fetch(element.type, []) +
        ALLOWED_ATTRS.fetch(element.value.to_s.downcase.to_sym, [])
      element.attr.keys.each do |key|
        element.attr.delete(key) unless allowed.include?(key.to_s)
      end
      %w[href src].each do |key|
        next unless element.attr.key?(key)

        element.attr[key] = safe_url?(element.attr[key]) ? element.attr[key].to_s : "#"
      end
    end
    private_class_method :sanitize_attrs!

    # Entity-encoded, whitespace-split and control-character-obfuscated
    # schemes must be decoded before the scheme check.
    def safe_url?(raw)
      text = raw.to_s
      3.times do
        decoded = CGI.unescapeHTML(text)
        decoded = decoded.gsub(NAMED_URL_ENTITY_PATTERN) { NAMED_URL_ENTITIES[$1.downcase] }
        break if decoded == text

        text = decoded
      end
      text = text.gsub(/[\u0000-\u001F\u007F]/, "").strip
      return true if text.empty? || text.start_with?("#")

      scheme = text[/\A([^:\/?#]*):/, 1]
      return true if scheme.nil?

      ALLOWED_URL_SCHEMES.include?(scheme.downcase)
    end
    private_class_method :safe_url?

    def checkbox_input?(element)
      element.value.to_s.downcase == "input" &&
        %w[checkbox].include?(element.attr["type"].to_s.downcase)
    end
    private_class_method :checkbox_input?
  end
end
