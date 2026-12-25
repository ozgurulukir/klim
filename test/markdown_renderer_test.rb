# frozen_string_literal: true

require_relative "test_helper"

class MarkdownRendererTest < AuditManagerTestCase
  def test_markdown_renderer_renders_gfm_and_neutralizes_xss
    md = <<~MD
      # Baslik

      | Sutun A | Sutun B |
      |---|---|
      | 1 | 2 |

      <script>alert("xss")</script>
      [kotu](javascript:alert(1))
    MD

    html = AuditManager::MarkdownRenderer.render(md)
    assert_includes html, "<h1"
    assert_includes html, "<table>"
    refute_includes html, "<script>"
    refute_includes html, "javascript:alert"
  end

  def test_markdown_renderer_sanitizes_footnotes_and_abbreviation_ials
    footnote_html = AuditManager::MarkdownRenderer.render(
      "x[^1] y[^2]\n\n[^1]: <script>alert(1)</script>\n\n[^2]: [bad](javascript:alert(1)) [data](data:text/html,x) [vb](vbscript:msgbox(1))\n"
    )
    refute_includes footnote_html, "<script>"
    refute_includes footnote_html, "</script>"
    %w[javascript: data: vbscript:].each { |scheme| refute_includes footnote_html, scheme }

    abbrev_html = AuditManager::MarkdownRenderer.render("ABBR\n\n*[ABBR]: x\n{: onclick=\"alert(1)\"\n}\n")
    refute_includes abbrev_html, "onclick"
    refute_includes abbrev_html, "alert(1)"
    assert_includes abbrev_html, "<abbr"
  end

  def test_markdown_renderer_neutralizes_raw_html_ial_and_obfuscated_urls
    r = AuditManager::MarkdownRenderer
    raw = r.render("{::nomarkdown}<script>alert(1)</script>{:/nomarkdown}")
    assert_includes raw, "&lt;script&gt;"
    refute_includes raw, "<script>"

    comment = r.render("<!--><script>alert(1)</script>-->")
    refute_includes comment, "<script>"

    meta = r.render("<meta http-equiv=\"refresh\" content=\"0;url=//evil\">")
    refute_includes meta, "http-equiv"
    refute_includes meta, "<meta"

    ial = r.render("[x](foo){: onclick=\"alert(1)\"}")
    assert_includes ial, "<a href=\"foo\">x</a>"
    refute_includes ial, "onclick"

    ["javascript:", "&#106;avascript:", "java\tscript:", "java\nscript:", "vbscript:", "data:"].each do |scheme|
      out = r.render("[x](#{scheme}alert(1))")
      assert_includes out, "href=\"#\"", "scheme #{scheme.inspect} bypassed: #{out}"
    end
    assert_includes r.render("![i](data:text/html,x)"), "src=\"#\""

    # Named HTML5 entities can hide the scheme separator or whitespace.
    ["javascript&colon;alert(1)", "&#106;avascript&colon;alert(1)"].each do |url|
      out = r.render("[x](#{url})")
      assert_includes out, "href=\"#\"", "named-entity url #{url.inspect} bypassed: #{out}"
    end
    img = r.render("![i](data&colon;image/svg+xml,x)")
    assert_includes img, "src=\"#\""
    refute_includes img, "data&colon;"
    assert_includes r.render("[ok](https://example.test/safe)"), "href=\"https://example.test/safe\""

    # Inner text survives unwrapping and legitimate URLs still render.
    assert_includes r.render("<b>bold</b> and <i>italic</i>"), "bold and italic"
    assert_includes r.render("[ok](https://example.test/a?b=1)"), "href=\"https://example.test/a?b=1\""
    assert_includes r.render("[mail](mailto:a@b.test)"), "href=\"mailto:a@b.test\""
    assert_includes r.render("- [x] done"), "checked=\"checked\""
  end

  def test_markdown_renderer_blocks_protocol_relative_urls_and_allows_relative_paths
    r = AuditManager::MarkdownRenderer

    ["//evil.example/path", "///evil.example/path", "&#47;&#47;evil.example/path", "&sol;&sol;evil.example/path"].each do |url|
      out = r.render("[x](#{url})")
      assert_includes out, "href=\"#\"", "protocol-relative url #{url.inspect} bypassed: #{out}"
    end

    assert_includes r.render("[reports](/reports)"), "href=\"/reports\""
    assert_includes r.render("[local](./foo)"), "href=\"./foo\""
  end

  def test_markdown_renderer_escapes_unsafe_abbreviation_values
    r = AuditManager::MarkdownRenderer
    out = r.render("*[<img src=x onerror=alert(1)>]: t\n\n[<img src=x onerror=alert(1)>]\n")
    assert_includes out, "&lt;img src=x onerror=alert(1)&gt;"
    refute_includes out, "<img"
    refute_includes out, "<abbr"

    svg_abbr = r.render("*[<svg/onload=alert(1)>]: t\n\n[<svg/onload=alert(1)>]\n")
    assert_includes svg_abbr, "&lt;svg/onload=alert(1)&gt;"
    refute_includes svg_abbr, "<svg"

    # Safe abbreviations and escaped titles keep their semantic markup.
    safe = r.render("ABBR\n\n*[ABBR]: <script>alert(1)</script>\n{: onclick=\"alert(1)\"\n}\n")
    assert_includes safe, "<abbr title=\"&lt;script&gt;alert(1)&lt;/script&gt;\">ABBR</abbr>"
    refute_includes safe, "onclick"
  end

  def test_markdown_renderer_escapes_math_with_ial_attributes
    r = AuditManager::MarkdownRenderer
    inline = r.render("a $$<script>alert(1)</script>$${: .x} b")
    assert_includes inline, "\\(&lt;script&gt;alert(1)&lt;/script&gt;\\)"
    refute_includes inline, "<script>"
    refute_includes inline, "<span"

    block = r.render("$$<script>alert(1)</script>$${: .x}\n")
    assert_includes block, "\\[&lt;script&gt;alert(1)&lt;/script&gt;\\]"
    refute_includes block, "<script>"
    refute_includes block, "<div"
  end

  def test_markdown_renderer_forbids_inline_options
    r = AuditManager::MarkdownRenderer
    bogus_engine = r.render("{::options math_engine=\"bogus\" /}\n\n$$<script>alert(1)</script>$$\n")
    assert_includes bogus_engine, "\\[&lt;script&gt;alert(1)&lt;/script&gt;\\]"
    refute_includes bogus_engine, "<script>"

    prefix = r.render("{::options footnote_prefix=\"<img src=x onerror=alert(1)>\" /}\n\nx[^1]\n\n[^1]: y\n")
    assert_includes prefix, "id=\"fnref:1\""
    refute_includes prefix, "<img"
    refute_includes prefix, "onerror"

    link_text = r.render("{::options footnote_link_text=\"<script>alert(1)</script>\" /}\n\nx[^1]\n\n[^1]: y\n")
    refute_includes link_text, "<script>"
    assert_includes link_text, ">1</a>"

    auto_id = r.render("{::options auto_id_prefix=\"<img src=x onerror=alert(1)>\" /}\n\n# Heading\n")
    assert_includes auto_id, "id=\"user-content-heading\""
    refute_includes auto_id, "<img"
  end

  def test_markdown_renderer_checks_blockquote_cite_url
    r = AuditManager::MarkdownRenderer
    ["javascript:alert(1)", "javascript&colon;alert(1)", "data:text/html,x"].each do |url|
      out = r.render("> q\n{: cite=\"#{url}\"}\n")
      assert_includes out, "<blockquote cite=\"#\">", "cite #{url.inspect} bypassed: #{out}"
      refute_includes out, url
    end
    assert_includes r.render("> q\n{: cite=\"https://example.test\"}\n"),
                    "<blockquote cite=\"https://example.test\">"
  end

  def test_markdown_renderer_preserves_safe_ial_refs_while_stripping_attrs
    r = AuditManager::MarkdownRenderer
    toc = r.render("* TOC\n{:toc onclick=\"alert(1)\" cite=\"javascript:alert(1)\"}\n\n# Heading\n\n## Sub\n")
    assert_includes toc, "id=\"markdown-toc\""
    assert_includes toc, "href=\"#user-content-heading\""
    assert_includes toc, "href=\"#user-content-sub\""
    refute_includes toc, "onclick"
    refute_includes toc, "javascript:"

    footnotes = r.render("x[^1]\n\n* Footnotes\n{:footnotes}\n\n[^1]: y\n")
    assert_includes footnotes, "<div class=\"footnotes\""
    refute_includes footnotes, "Footnotes"
  end

  def test_markdown_renderer_handles_deep_nesting_gracefully
    r = AuditManager::MarkdownRenderer
    deep = r.render(("- " * 300) + "x")
    assert_includes deep, "<pre>"
    assert_includes deep, "x</pre>"

    deep_html = r.render(("- " * 300) + "<script>alert(1)</script>")
    assert_includes deep_html, "&lt;script&gt;alert(1)&lt;/script&gt;"
    refute_includes deep_html, "<script>"
  end

  def test_markdown_renderer_allowlists_classes_and_prefixes_user_ids
    r = AuditManager::MarkdownRenderer

    # UI-spoofing classes are stripped while structural/language classes survive.
    spoof = r.render("warning\n{: #dashboard-runs .alert-error .btn-primary .badge-ok .fake-alert}\n")
    refute_includes spoof, "alert-error"
    refute_includes spoof, "btn-primary"
    refute_includes spoof, "badge-ok"
    refute_includes spoof, "fake-alert"
    refute_includes spoof, "id=\"dashboard-runs\""
    assert_includes spoof, "id=\"user-content-dashboard-runs\""

    code = r.render("```ruby\nputs 1\n```\n{: .alert-error #my-code}\n")
    assert_includes code, "language-ruby"
    refute_includes code, "alert-error"
    assert_includes code, "id=\"user-content-my-code\""

    task = r.render("- [x] done\n")
    assert_includes task, "class=\"task-list\""
    assert_includes task, "class=\"task-list-item\""
    assert_includes task, "class=\"task-list-item-checkbox\""

    # Explicit inline {#...} and IAL {: #...} IDs on headings are prefixed,
    # as are auto-generated heading IDs; TOC/footnote IDs remain intact.
    inline_id = r.render("# Title {#dashboard-runs}\n")
    refute_includes inline_id, "id=\"dashboard-runs\""
    assert_includes inline_id, "id=\"user-content-dashboard-runs\""

    ial_heading = r.render("* TOC\n{:toc}\n\n# Auto Heading\n\n# Custom\n{: #live-poll-toggle .alert-success}\n")
    assert_includes ial_heading, "id=\"markdown-toc\""
    assert_includes ial_heading, "id=\"user-content-auto-heading\""
    assert_includes ial_heading, "href=\"#user-content-auto-heading\""
    refute_includes ial_heading, "id=\"live-poll-toggle\""
    assert_includes ial_heading, "id=\"user-content-live-poll-toggle\""
    assert_includes ial_heading, "href=\"#user-content-live-poll-toggle\""
    refute_includes ial_heading, "alert-success"

    # Explicit IAL cannot spoof footnote or abbreviation IDs/classes.
    fn_spoof = r.render("hi\n{: #fn:1}\n")
    assert_includes fn_spoof, "id=\"user-content-fn:1\""
    refute_includes fn_spoof, "id=\"fn:1\""

    abbrev_spoof = r.render("ABBR\n\n*[ABBR]: desc\n{: #dashboard-poll-state .alert-error onclick=\"alert(1)\"}\n")
    assert_includes abbrev_spoof, "id=\"user-content-dashboard-poll-state\""
    refute_includes abbrev_spoof, "id=\"dashboard-poll-state\""
    refute_includes abbrev_spoof, "alert-error"
    refute_includes abbrev_spoof, "onclick"
  end

  def test_markdown_renderer_prefixes_all_heading_ids_single_time
    r = AuditManager::MarkdownRenderer

    %w[dashboard-runs live-poll-toggle dashboard-poll-state].each do |slug|
      literal = r.render("# #{slug}\n")
      assert_includes literal, "id=\"user-content-#{slug}\""
      refute_includes literal, "id=\"#{slug}\""
      refute_includes literal, "user-content-user-content-"
    end

    inline = r.render("# dashboard-runs {#dashboard-runs}\n")
    assert_includes inline, "id=\"user-content-dashboard-runs\""
    refute_includes inline, "id=\"dashboard-runs\""
    refute_includes inline, "user-content-user-content-"

    ial = r.render("# dashboard-runs\n{: #dashboard-runs}\n")
    assert_includes ial, "id=\"user-content-dashboard-runs\""
    refute_includes ial, "id=\"dashboard-runs\""
    refute_includes ial, "user-content-user-content-"

    toc = r.render("* TOC\n{:toc}\n\n# dashboard-runs\n\n# dashboard-runs {#dashboard-runs}\n")
    assert_includes toc, "href=\"#user-content-dashboard-runs\""
    refute_includes toc, "href=\"#dashboard-runs\""
  end

  def test_markdown_renderer_rewrites_manual_fragment_links_and_keeps_footnotes_consistent
    r = AuditManager::MarkdownRenderer
    out = r.render(<<~MD)
      * TOC
      {:toc}

      [jump](#auto-heading) [literal](#dashboard-runs) [missing](#does-not-exist)
      [external](https://example.test/#dashboard-runs)

      # Auto Heading

      # dashboard-runs

      note[^1]

      [^1]: see [back](#auto-heading)
    MD

    assert_includes out, "href=\"#user-content-auto-heading\""
    assert_includes out, "href=\"#user-content-dashboard-runs\""
    assert_includes out, "href=\"#does-not-exist\""
    assert_includes out, "href=\"https://example.test/#dashboard-runs\""
    refute_includes out, "href=\"#auto-heading\""
    refute_includes out, "href=\"#dashboard-runs\""
    assert_includes out, "id=\"fnref:1\""
    assert_includes out, "href=\"#fn:1\""
    assert_includes out, "id=\"fn:1\""
    assert_includes out, "href=\"#fnref:1\""
  end

  def test_markdown_renderer_rejects_auto_ids_ial_refs
    r = AuditManager::MarkdownRenderer
    out = r.render("1\n: def\n{: auto_ids-main-content}\n")
    assert_includes out, "<dt>1</dt>"
    refute_includes out, "id=\"main-content\""
    refute_includes out, "id=\"user-content-main-content\""

    toc = r.render("* TOC\n{:toc}\n\n# Heading\n")
    assert_includes toc, "id=\"markdown-toc\""
    assert_includes toc, "href=\"#user-content-heading\""

    footnotes = r.render("x[^1]\n\n* Footnotes\n{:footnotes}\n\n[^1]: y\n")
    assert_includes footnotes, "<div class=\"footnotes\""

    standalone = r.render("![a](https://example.test/a.png){: standalone}\n")
    assert_includes standalone, "<figure>"
    assert_includes standalone, "<figcaption>a</figcaption>"
  end

  def test_markdown_renderer_rewrites_fragment_links_for_abbreviation_ids_only
    r = AuditManager::MarkdownRenderer

    abbrev = r.render("ABBR\n\n*[ABBR]: desc\n{: #foo}\n\n[jump](#foo)\n")
    assert_includes abbrev, "<abbr id=\"user-content-foo\" title=\"desc\">ABBR</abbr>"
    assert_includes abbrev, "href=\"#user-content-foo\""
    refute_includes abbrev, "href=\"#foo\""

    footnote = r.render("x[^1]\n\n[^1]: y\n{: #foo}\n\n[jump](#foo)\n")
    assert_includes footnote, "href=\"#foo\""
    refute_includes footnote, "href=\"#user-content-foo\""
  end

  def test_markdown_renderer_sanitizes_embedded_abbrev_elements_and_deletes_safely
    r = AuditManager::MarkdownRenderer

    # Build a synthetic AST with an Element inside :abbrev_attr carrying
    # symbol-keyed IAL attributes and invalid non-hash/element entries.
    root = Kramdown::Element.new(:root)
    bad_el = Kramdown::Element.new(
      :abbreviation,
      "ABBR",
      { onclick: "alert(1)", id: "dashboard-runs", class: "alert-error" },
      ial: { onclick: "alert(1)", id: "x", class: "badge-ok" }
    )
    root.options[:abbrev_attr] = {
      "BAD_STR" => "not-a-hash",
      "BAD_NUM" => 42,
      "EL" => bad_el,
      "HASH" => { onclick: "alert(1)", id: "poll", class: "alert-error highlight", href: "javascript:alert(1)" }
    }

    r.send(:sanitize_tree!, root, {}.compare_by_identity)

    abbrev = root.options[:abbrev_attr]
    refute abbrev.key?("BAD_STR")
    refute abbrev.key?("BAD_NUM")
    assert_nil bad_el.options[:ial]
    assert_equal({ "id" => "user-content-dashboard-runs" }, bad_el.attr)
    assert_equal({ "id" => "user-content-poll", "class" => "highlight" }, abbrev["HASH"])
  end

  def test_markdown_renderer_escapes_standalone_image_figcaption_alt
    r = AuditManager::MarkdownRenderer

    # Kramdown interpolates the alt into <figcaption> unescaped; the sanitizer
    # must not let that emit a live tag.
    injected = r.render("![<img src=x onerror=alert(1)>](https://example.test/a.png){: standalone}\n")
    assert_includes injected, "<figure>"
    assert_includes injected, "alt=\"&lt;img src=x onerror=alert(1)&gt;\""
    figcaption = injected[%r{<figcaption>(.*)</figcaption>}, 1]
    assert_equal "&lt;img src=x onerror=alert(1)&gt;", figcaption
    refute_includes figcaption.to_s, "<"

    # A benign ampersand must stay correct in BOTH the attribute and the caption
    # (no double-escaping of the attribute, no raw ampersand in the caption).
    benign = r.render("![Tom & Jerry](u.png){: standalone}\n")
    assert_includes benign, "alt=\"Tom &amp; Jerry\""
    assert_includes benign, "<figcaption>Tom &amp; Jerry</figcaption>"

    # An entity-encoded alt must render as literal text rather than
    # reconstituting a tag once a browser decodes the caption.
    entity = r.render("![a &#60;b&#62; c](u.png){: standalone}\n")
    assert_includes entity, "<figcaption>a &amp;#60;b&amp;#62; c</figcaption>"
    refute_includes entity, "<figcaption>a &#60;b&#62; c</figcaption>"
    refute_match(%r{<figcaption>.*<b>.*</figcaption>}, entity)
  end

  def test_markdown_renderer_normalizes_encoded_fragment_links
    r = AuditManager::MarkdownRenderer

    # Percent-encoded, uppercase and entity-escaped fragments all address the
    # same auto-generated heading id.
    out = r.render("# Auto Heading\n\n[x](#Auto%20Heading) [y](#Auto-Heading) [z](#Auto&#32;Heading)\n")
    assert_equal 3, out.scan("href=\"#user-content-auto-heading\"").length
    refute_includes out, "href=\"#Auto%20Heading\""
    refute_includes out, "href=\"#Auto-Heading\""
    refute_includes out, "href=\"#Auto&#32;Heading\""

    # Unknown targets and full URLs stay untouched (rewrite only if the id exists).
    missing = r.render("# Auto Heading\n\n[a](#Missing) [b](#Auto%20Missing) [c](https://example.test/#Auto-Heading)\n")
    assert_includes missing, "href=\"#Missing\""
    assert_includes missing, "href=\"#Auto%20Missing\""
    assert_includes missing, "href=\"https://example.test/#Auto-Heading\""

    # Abbreviation ids still match, and already-prefixed fragments are left alone.
    abbrev = r.render("ABBR\n\n*[ABBR]: desc\n{: #foo}\n\n[jump](#foo) [again](#user-content-foo)\n")
    assert_includes abbrev, "<abbr id=\"user-content-foo\" title=\"desc\">ABBR</abbr>"
    assert_equal 2, abbrev.scan("href=\"#user-content-foo\"").length
    refute_includes abbrev, "user-content-user-content-"
  end

  def test_markdown_renderer_deduplicates_repeated_ids
    r = AuditManager::MarkdownRenderer

    out = r.render("# Heading {#user-content-heading}\n\n# Heading\n")
    assert_equal 1, out.scan("id=\"user-content-heading\"").length
    assert_equal 1, out.scan("id=\"user-content-heading-1\"").length
    ids = out.scan(/id="([^"]+)"/).flatten
    assert_equal ids.uniq, ids

    # The reverse order (auto id first, explicit id second) is also deduplicated.
    reversed = r.render("# Heading\n\n# Heading {#user-content-heading}\n")
    ids = reversed.scan(/id="(user-content-heading(?:-\d+)?)"/).flatten
    assert_equal 2, ids.length
    assert_equal ids.uniq, ids

    # Deduplication stays inside the user-content- namespace and nothing is
    # double-prefixed.
    refute_includes out, "user-content-user-content-"
    assert_equal ids.uniq.length, ids.length
  end

  def test_markdown_renderer_ignores_unused_abbreviation_ids_when_deduplicating_and_rewriting
    r = AuditManager::MarkdownRenderer

    # An unused abbreviation definition must not reserve the heading's ID.
    heading = r.render("# Foo {#user-content-foo}\n\n*[UNUSED]: desc\n{: #foo}\n")
    assert_equal 1, heading.scan("id=\"user-content-foo\"").length
    refute_includes heading, "<abbr"
    refute_includes heading, "user-content-foo-1"

    # A fragment link must resolve to the heading rather than a non-existent
    # ID reserved by an unused abbreviation.
    linked = r.render("# Foo\n\n[jump](#foo)\n\n*[UNUSED]: desc\n{: #foo}\n")
    assert_includes linked, "<h1 id=\"user-content-foo\">Foo</h1>"
    assert_includes linked, "href=\"#user-content-foo\""
    refute_includes linked, "href=\"#foo\""
    refute_includes linked, "user-content-foo-1"

    # With no element or rendered abbreviation owning the ID, the fragment is
    # left untouched instead of pointing at a non-existent target.
    dangling = r.render("[jump](#foo)\n\n*[UNUSED]: desc\n{: #foo}\n")
    assert_includes dangling, "href=\"#foo\""
    refute_includes dangling, "user-content-foo"
  end

  def test_markdown_renderer_deduplicates_rendered_abbreviation_ids_in_document_order
    r = AuditManager::MarkdownRenderer

    # Duplicate explicit IDs across rendered abbreviations get unique suffixes.
    out = r.render("# Foo\n\nA and B\n\n*[A]: desc\n{: #foo}\n\n*[B]: desc\n{: #foo}\n")
    assert_includes out, "<h1 id=\"user-content-foo\">Foo</h1>"
    assert_includes out, "<abbr id=\"user-content-foo-1\" title=\"desc\">A</abbr>"
    assert_includes out, "<abbr id=\"user-content-foo-2\" title=\"desc\">B</abbr>"
    ids = out.scan(/id="([^"]+)"/).flatten
    assert_equal ids.uniq, ids

    # Fragment links and TOC stay consistent with the deduplicated IDs.
    linked = r.render(<<~MD)
      * TOC
      {:toc}

      # Foo

      [jump](#foo) [second](#user-content-foo-1)

      A and B

      *[A]: desc
      {: #foo}

      *[B]: desc
      {: #foo}
    MD
    assert_includes linked, "<h1 id=\"user-content-foo\">Foo</h1>"
    assert_includes linked, "href=\"#user-content-foo\""
    assert_includes linked, "href=\"#user-content-foo-1\""
    assert_includes linked, "<abbr id=\"user-content-foo-1\" title=\"desc\">A</abbr>"
    assert_includes linked, "<abbr id=\"user-content-foo-2\" title=\"desc\">B</abbr>"
    refute_includes linked, "href=\"#foo\""
    ids = linked.scan(/id="([^"]+)"/).flatten
    assert_equal ids.uniq, ids

    # Element-valued abbreviation IALs also deduplicate their `attr` ID.
    root = Kramdown::Element.new(:root)
    root.children << Kramdown::Element.new(:header, nil, { "id" => "user-content-foo" })
    root.children << Kramdown::Element.new(:abbreviation, "ABBR")
    root.options[:abbrev_attr] = {
      "ABBR" => Kramdown::Element.new(:unused, nil, { "id" => "user-content-foo" })
    }
    r.send(:deduplicate_ids!, root)
    assert_equal "user-content-foo", root.children.first.attr["id"]
    assert_equal "user-content-foo-1", root.options[:abbrev_attr]["ABBR"].attr["id"]
  end

  def test_markdown_renderer_deduplicates_whitespace_variant_abbreviation_references_once
    r = AuditManager::MarkdownRenderer

    # Kramdown normalizes whitespace when resolving abbreviation definitions,
    # so `A  B` and `A B` share one IAL hash and must get a single suffix.
    out = r.render("# Foo\n\n*[A B]: desc\n{: #foo}\n\nA  B and A B\n")
    assert_includes out, "<h1 id=\"user-content-foo\">Foo</h1>"
    assert_equal 1, out.scan("<abbr id=\"user-content-foo-1\" title=\"desc\">").length
    assert_includes out, "<abbr title=\"desc\">A B</abbr>"
    refute_includes out, "user-content-foo-1-1"
    ids = out.scan(/id="([^"]+)"/).flatten
    assert_equal 2, ids.length
    assert_equal 2, ids.uniq.length
  end

  def test_markdown_renderer_emits_abbreviation_id_only_on_first_use
    r = AuditManager::MarkdownRenderer

    out = r.render("*[A B]: desc\n{: #foo}\n\nA B and A B again, [jump](#foo)\n")
    assert_equal 1, out.scan("<abbr id=\"user-content-foo\" title=\"desc\">A B</abbr>").length
    assert_equal 1, out.scan("<abbr title=\"desc\">A B</abbr>").length
    assert_includes out, "href=\"#user-content-foo\""
    refute_includes out, "<abbr id=\"user-content-foo\" title=\"desc\">A B</abbr> and <abbr id="
    ids = out.scan(/id="([^"]+)"/).flatten
    assert_equal ids.uniq, ids
  end

  def test_markdown_renderer_ignores_unused_element_abbreviation_ials_as_fragment_targets
    r = AuditManager::MarkdownRenderer

    # An unused Element-valued abbreviation IAL must not reserve the
    # heading's ID, and a fragment with no rendered owner stays untouched
    # instead of pointing at the never-rendered container.
    root = Kramdown::Element.new(:root)
    root.children << Kramdown::Element.new(:header, "Foo", { "id" => "user-content-foo" })
    root.children << Kramdown::Element.new(:a, "jump", { "href" => "#foo" })
    root.children << Kramdown::Element.new(:a, "dangling", { "href" => "#bar" })
    root.options[:abbrev_attr] = {
      "UNUSED" => Kramdown::Element.new(:unused, nil, { "id" => "user-content-foo" }),
      "DANGLING" => Kramdown::Element.new(:unused, nil, { "id" => "user-content-bar" })
    }
    r.send(:deduplicate_ids!, root)
    r.send(:rewrite_fragment_hrefs!, root)

    assert_equal "user-content-foo", root.children[0].attr["id"]
    assert_equal "#user-content-foo", root.children[1].attr["href"]
    assert_equal "#bar", root.children[2].attr["href"]
  end

  def test_markdown_renderer_abbreviation_before_heading_keeps_unsuffixed_id
    r = AuditManager::MarkdownRenderer

    # The abbreviation renders before the heading, so it keeps the
    # unsuffixed ID; the heading is suffixed and TOC/jump links follow.
    out = r.render(<<~MD)
      * TOC
      {:toc}

      ABBR

      # Foo {#foo}

      [jump](#foo)

      *[ABBR]: desc
      {: #foo}
    MD
    assert_includes out, "<abbr id=\"user-content-foo\" title=\"desc\">ABBR</abbr>"
    assert_includes out, "<h1 id=\"user-content-foo-1\">Foo</h1>"
    assert_includes out, "href=\"#user-content-foo-1\""
    assert_includes out, "href=\"#user-content-foo\""
    refute_includes out, "href=\"#foo\""
    ids = out.scan(/id="([^"]+)"/).flatten
    assert_equal ids.uniq, ids
  end
end
