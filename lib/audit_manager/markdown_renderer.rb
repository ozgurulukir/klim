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
    URL_ATTRS = %w[href src cite].freeze
    ALLOWED_ATTRS = {
      a: %w[href].freeze,
      img: %w[src alt width height].freeze,
      td: %w[align].freeze,
      th: %w[align].freeze,
      ol: %w[start].freeze,
      input: %w[type checked disabled].freeze,
      blockquote: %w[cite].freeze
    }.freeze
    # Inline {::options} can override converter options (math_engine,
    # footnote_prefix, footnote_link_text, ...) and unlock raw HTML fallbacks.
    FORBIDDEN_INLINE_OPTIONS = Kramdown::Options.definitions.keys.freeze
    # IAL :refs that only trigger safe structural features in Kramdown's HTML
    # converter (TOC, footnote placement, standalone images, auto IDs).
    SAFE_IAL_REF_PATTERN = /\A(?:toc|footnotes|standalone|auto_ids(?:-[\w-]+)?)\z/
    # Kramdown's abbreviation converter emits el.value as raw HTML.
    UNSAFE_ABBREV_VALUE = /[<>&"'\u0000-\u001F\u007F]/

    module_function

    def render(markdown_text)
      source = markdown_text.to_s
      doc = Kramdown::Document.new(
        source,
        input: "GFM",
        hard_wrap: false,
        html_to_native: false,
        auto_ids: true,
        forbidden_inline_options: FORBIDDEN_INLINE_OPTIONS.dup
      )

      sanitize_tree!(doc.root, {}.compare_by_identity)
      doc.to_html
    rescue Kramdown::Error
      "<pre>#{CGI.escapeHTML(source.to_s)}</pre>\n"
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
        when :abbreviation
          # Only plain-text abbreviations can stay; unsafe values become
          # inert text nodes that Kramdown's HTML converter escapes.
          if child.value.to_s.match?(UNSAFE_ABBREV_VALUE)
            sanitized << Kramdown::Element.new(:text, child.value.to_s)
          else
            sanitize_attrs!(child)
            sanitize_tree!(child, seen)
            sanitized << child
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
      URL_ATTRS.each do |attr_key|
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

    def sanitize_ial!(element)
      ial = element.options[:ial]
      return unless ial.is_a?(Hash)

      refs = ial[:refs]
      safe_refs = refs.is_a?(Array) ? refs.select { |ref| ref.is_a?(String) && SAFE_IAL_REF_PATTERN.match?(ref) } : []
      if safe_refs.empty?
        element.options.delete(:ial)
      else
        element.options[:ial] = { refs: safe_refs }
      end
    end
    private_class_method :sanitize_ial!

    def sanitize_attrs!(element)
      # IAL attributes ({: onclick=...}) are merged by the converter after
      # parsing, so they have to be removed at the AST stage as well; only
      # safe structural :refs (e.g. {:toc}) are preserved.
      sanitize_ial!(element)
      # MathJax's no-attribute path escapes the math value; any attribute
      # switches Kramdown to a raw `$...$` span/div branch.
      if element.type == :math
        element.attr.clear
        return
      end
      # For raw HTML elements the tag name (value), not the kramdown node
      # type, decides which attributes are allowed (e.g. task checkboxes).
      allowed = allowed_attributes_for(element)
      element.attr.keep_if { |key, _| allowed.include?(key.to_s) }
      URL_ATTRS.each do |key|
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
