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
    NAMED_URL_ENTITY_PATTERN = /&(colon|tab|newline|sol|bsol);/i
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

      sanitize_tree!(doc.root, {}.compare_by_identity)
      doc.to_html
    end

    def sanitize_tree!(element, seen = {}.compare_by_identity)
      return unless element.respond_to?(:children=)
      return if seen[element]

      seen[element] = true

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
            sanitize_tree!(child, seen)
            sanitized << child
          else
            # An HTML element is unwrapped to its children: its attributes
            # are dropped and its text survives (e.g. <b>bold</b> -> bold).
            sanitize_tree!(child, seen)
            sanitized.concat(child.children || [])
          end
        else
          sanitize_attrs!(child)
          sanitize_tree!(child, seen)
          sanitized << child
        end
      end
      element.children = sanitized

      # Footnote references store their definition subtree in `value`, and
      # abbreviation IALs live in root options. The converter renders both
      # outside `children`, so they need sanitizing explicitly.
      sanitize_embedded_values!(element, seen)
    end
    private_class_method :sanitize_tree!

    # Walk Element-valued node values and options (footnote definitions,
    # abbreviation attributes, IAL payloads) that `sanitize_tree!` cannot
    # reach via `children`. A seen set guards against cyclic references.
    def sanitize_embedded_values!(element, seen)
      sanitize_tree_value!(element.value, seen)
      element.options.each_value do |value|
        attribute_hash = element.options[:abbrev_attr].is_a?(Hash) && element.options[:abbrev_attr].equal?(value)
        sanitize_tree_value!(value, seen, attribute_hash: attribute_hash)
      end
    end
    private_class_method :sanitize_embedded_values!

    def sanitize_tree_value!(value, seen, attribute_hash: false)
      case value
      when Kramdown::Element
        sanitize_tree!(value, seen)
        sanitize_attrs!(value) unless attribute_hash
        sanitize_embedded_values!(value, seen)
      when Hash
        value.each do |key, entry|
          if attribute_hash
            sanitize_attr_hash!(value, key, entry, seen)
          else
            sanitize_tree_value!(entry, seen)
          end
        end
      when Array
        value.each { |entry| sanitize_tree_value!(entry, seen) }
      end
    end
    private_class_method :sanitize_tree_value!

    # Abbreviation IAL values may be plain attribute hashes or Element
    # subtrees; both must satisfy the same attribute allowlist.
    def sanitize_attr_hash!(hash, key, raw, seen)
      unless raw.is_a?(Hash) || raw.is_a?(Kramdown::Element)
        hash.delete(key)
        return
      end

      attrs = raw.is_a?(Hash) ? raw : raw.attr
      allowed = COMMON_ATTRS + ALLOWED_ATTRS.fetch(:abbreviation, [])
      attrs.keep_if { |attr_key, _| allowed.include?(attr_key.to_s) }
      %w[href src].each do |attr_key|
        next unless attrs.key?(attr_key)

        attrs[attr_key] = safe_url?(attrs[attr_key]) ? attrs[attr_key].to_s : "#"
      end
      sanitize_tree!(raw, seen) if raw.is_a?(Kramdown::Element)
    end
    private_class_method :sanitize_attr_hash!

    def allowed_attributes_for(element)
      COMMON_ATTRS + ALLOWED_ATTRS.fetch(element.type, []) +
        ALLOWED_ATTRS.fetch(element.value.to_s.downcase.to_sym, [])
    end
    private_class_method :allowed_attributes_for

    def sanitize_attrs!(element)
      # IAL attributes ({: onclick=...}) are merged by the converter after
      # parsing, so they have to be removed at the AST stage as well.
      element.options.delete(:ial)
      # For raw HTML elements the tag name (value), not the kramdown node
      # type, decides which attributes are allowed (e.g. task checkboxes).
      allowed = allowed_attributes_for(element)
      element.attr.keep_if { |key, _| allowed.include?(key.to_s) }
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
        decoded = decoded.gsub(NAMED_URL_ENTITY_PATTERN) { NAMED_URL_ENTITIES[::Regexp.last_match(1).downcase] }
        break if decoded == text

        text = decoded
      end
      text = text.gsub(/[\u0000-\u001F\u007F]/, "").strip
      return true if text.empty? || text.start_with?("#")

      scheme = text[%r{\A([^:/?#]*):}, 1]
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
