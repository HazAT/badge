require 'timeout'
require 'mini_magick'
require 'open-uri'

module Badge
  class Runner
    @@retry_attemps = 0
    @@rsvg_enabled = true

    def run(path, options)
      check_tools!
      UI.verbose "Verbose active... VERSION: #{Badge::VERSION}".blue
      UI.verbose "Parameters: #{options.values.inspect}".blue

      # If custom glob is provided, use legacy behavior for backward compatibility
      if options[:glob]
        UI.verbose "Using custom glob pattern (legacy mode)".blue
        glob = options[:glob]
        app_icons = Dir.glob("#{path}#{glob}")
      else
        # Use new IconCatalog approach to intelligently detect icon formats
        UI.verbose "Using smart icon detection with Contents.json parsing".blue
        catalogs = IconCatalog.find_catalogs(path, options[:glob])
        app_icons = catalogs.flat_map(&:badgeable_icons)
      end

      UI.verbose "Found #{app_icons.count} icon file(s) to badge".blue

      if options[:custom] && !File.exist?(options[:custom])
        UI.error("Could not find custom badge image")
        UI.user_error!("Specify a valid custom badge image path!")
      end

      alpha_channel = false
      if options[:alpha_channel]
        alpha_channel = true
      end

      if app_icons.count > 0
        UI.message "Start adding badges...".green

        shield = nil
        begin
          timeout = Badge.shield_io_timeout
          timeout = options[:shield_io_timeout] if options[:shield_io_timeout]
          Timeout.timeout(timeout.to_i) do
            shield = load_shield(options[:shield], options[:shield_parameters], options[:shield_base_url]) if options[:shield]
          end
        rescue Timeout::Error
          UI.error "Error loading image from shields.io timeout reached. Use --verbose for more info".red
        rescue OpenURI::HTTPError => error
          response = error.io
          UI.error "Error loading image from shields.io response Error. Use --verbose for more info".red
          UI.verbose response.status if FastlaneCore::Globals.verbose?
        rescue MiniMagick::Invalid
          UI.error "Error validating image from shields.io. Use --verbose for more info".red
        rescue Exception => error
          UI.error "Other error occured. Use --verbose for more info".red
          UI.verbose error if FastlaneCore::Globals.verbose?
        end

        if options[:shield] && shield == nil
          if @@retry_attemps >= Badge.shield_io_retries
            UI.error "Cannot load image from shields.io skipping it...".red
          else
            UI.message "Waiting for #{timeout.to_i}s and retry to load image from shields.io tries remaining: #{Badge.shield_io_retries - @@retry_attemps}".red
            sleep timeout.to_i
            @@retry_attemps += 1
            return run(path, options)
          end
        end

        icon_changed = false
        app_icons.each do |full_path|
          icon_path = Pathname.new(full_path)
          icon = MiniMagick::Image.new(full_path)

          result = MiniMagick::Image.new(full_path)

          if options[:grayscale]
            result.colorspace 'gray'
            icon_changed = true
          end
          if !options[:no_badge]
            result = add_badge(options[:custom], options[:dark], icon, options[:alpha], alpha_channel, options[:badge_gravity])
            icon_changed = true
          end
          if shield
            result = add_shield(icon, result, shield, alpha_channel, options[:shield_gravity], options[:shield_no_resize], options[:shield_scale], options[:shield_geometry])
            icon_changed = true
          end
          if icon_changed
            # Preserve the original file format (webp, jpg, png, ...) so we
            # don't silently write PNG bytes into a .webp filename. Falls back
            # to png if the input has no recognizable extension.
            ext = icon_path.extname.downcase.delete('.')
            write_image(result, full_path, ext.empty? ? 'png' : ext)
          end
        end
        if icon_changed
          UI.message "Badged \\o/!".green
        else
          UI.message "Did nothing... Enable --verbose for more info.".red
        end
      else
        UI.error "Could not find any app icons...".red
      end
    end

    def add_shield(icon, result, shield, alpha_channel, shield_gravity, shield_no_resize, shield_scale, shield_geometry)
      UI.message "'#{icon.path}'"
      UI.verbose "Adding shields.io image ontop of icon".blue

      shield_scale = shield_scale ? shield_scale.to_f : 1.0

      if @@rsvg_enabled
        new_path = "#{shield.path}.png"
        begin
          # Use argv-form system() instead of backticks so paths and scale
          # values can never be interpreted by the shell (avoids e.g. the
          # "Multiple SVG files are only allowed for PDF and (E)PS output"
          # error caused by unquoted shield paths, #54).
          if shield_no_resize
            system('rsvg-convert', '-z', shield_scale.to_s,
                   '-o', new_path, '--', shield.path)
          else
            system('rsvg-convert',
                   '-w', (icon.width * shield_scale).to_i.to_s, '-a',
                   '-o', new_path, '--', shield.path)
          end
        rescue Exception => error
          UI.error "Other error occured. Use --verbose for more info".red
          UI.verbose error if FastlaneCore::Globals.verbose?
        end
        new_shield = MiniMagick::Image.open(new_path)
      else
        new_shield = MiniMagick::Image.open(shield.path)
        if icon.width > new_shield.width && !shield_no_resize
          new_shield.resize "#{(icon.width * shield_scale).to_i}x#{icon.height}<"
        else
          new_shield.resize "#{icon.width}x#{icon.height}>"
        end
      end

      result = composite(result, new_shield, alpha_channel, shield_gravity || "north", shield_geometry)
    end

    def load_shield(shield_string, shield_parameters, shield_base_url = nil)
      svg_base = shield_base_url || Badge.shield_svg_base_url
      png_base = shield_base_url || Badge.shield_base_url
      url = (@@rsvg_enabled ? svg_base : png_base) + Badge.shield_path + shield_string + (@@rsvg_enabled ? ".svg" : ".png")
      if shield_parameters
        url = url + "?" + shield_parameters
      end

      UI.verbose "Trying to load image from shields.io. Timeout: #{Badge.shield_io_timeout}s".blue
      UI.verbose "URL: #{url}".blue

      MiniMagick::Image.open(url)
    end

    def check_tools!
        if !`which rsvg-convert`.include?('rsvg-convert')
          UI.important("Install RSVG to get better results for shields on top of your icon")
          UI.important("")
          UI.important("Install it using (RSVG):")
          UI.command("brew install librsvg")
          UI.important("")
          @@rsvg_enabled = false
        end
        return if `which convert`.include?('convert')
        return if `which gm`.include?('gm')

        UI.error("You have to install ImageMagick or GraphicsMagick to use `badge`")
        UI.error("")
        UI.error("Install it using (ImageMagick):")
        UI.command("brew install imagemagick")
        UI.error("")
        UI.error("Install it using (GraphicsMagick):")
        UI.command("brew install graphicsmagick")
        UI.error("")
        UI.error("If you don't have homebrew, visit http://brew.sh")

        UI.user_error!("Install ImageMagick and start your lane again!")
    end

    def add_badge(custom_badge, dark_badge, icon, alpha_badge, alpha_channel, badge_gravity)
      UI.message "'#{icon.path}'"
      UI.verbose "Adding badge image ontop of icon".blue
      if custom_badge && File.exist?(custom_badge) # check if custom image is provided
        badge = MiniMagick::Image.open(custom_badge)
      else
        if alpha_badge
          badge = MiniMagick::Image.open(dark_badge ? Badge.alpha_dark_badge : Badge.alpha_light_badge)
        else
          badge = MiniMagick::Image.open(dark_badge ? Badge.beta_dark_badge : Badge.beta_light_badge)
        end
      end

      badge.resize "#{icon.width}x#{icon.height}"
      result = composite(icon, badge, alpha_channel, badge_gravity || "SouthEast")
    end

    # Writes +image+ to +path+ encoded as +format+ (png, webp, jpg, ...).
    #
    # We don't use MiniMagick::Image#format here: on mini_magick 4.x it always
    # shells out to `convert`, which becomes `magick convert` on ImageMagick 7.
    # Recent IM7 releases print a one-line deprecation warning for that, and
    # mini_magick 4.x crashes while stripping it from stderr
    # (`undefined method 'join' for nil`).
    def write_image(image, path, format)
      convert_tool do |convert|
        convert << image.path
        convert << "#{format}:#{path}"
      end
    end

    # Yields the tool for a plain `convert`-style command.
    def convert_tool(&block)
      if MiniMagick.respond_to?(:convert)
        # mini_magick >= 5 already runs `magick` on IM7 and `convert` on IM6.
        MiniMagick.convert(&block)
      elsif MiniMagick.imagemagick7?
        # mini_magick 4.x on IM7: call `magick` directly, not `magick convert`.
        MiniMagick::Tool::Magick.new(&block)
      else
        # mini_magick 4.x on IM6 or GraphicsMagick.
        MiniMagick::Tool::Convert.new(&block)
      end
    end

    # How GraphicsMagick is selected differs by mini_magick version:
    #   4.x    MiniMagick.graphicsmagick?
    #   5.1+   MiniMagick.graphicsmagick config flag
    #   5.0.x  only via cli_prefix "gm" (the flag didn't exist yet)
    def graphicsmagick?
      return MiniMagick.graphicsmagick? if MiniMagick.respond_to?(:graphicsmagick?)
      return true if MiniMagick.respond_to?(:graphicsmagick) && MiniMagick.graphicsmagick
      Array(MiniMagick.cli_prefix).include?('gm')
    end

    # Draws +overlay+ on top of +image+ and returns the result as a new PNG
    # image the same size as +image+.
    #
    # On ImageMagick we don't use MiniMagick::Image#composite (the standalone
    # `composite` tool): on ImageMagick 7 its output takes the overlay's size
    # when the overlay is smaller than the base, which cropped icons down to
    # the shield. `convert base overlay -composite` always keeps the base size.
    # GraphicsMagick's `convert` has no -composite, so it keeps the old path.
    def composite(image, overlay, alpha_channel, gravity, geometry = nil)
      if graphicsmagick?
        return image.composite(overlay, 'png') do |c|
          c.compose "Over"
          c.alpha 'On' if alpha_channel
          c.gravity gravity
          c.geometry geometry if geometry
        end
      end

      output = MiniMagick::Utilities.tempfile('.png')
      convert_tool do |c|
        c << image.path
        c << overlay.path
        c << '-alpha' << 'On' if alpha_channel
        c << '-gravity' << gravity
        c << '-geometry' << geometry if geometry
        c << '-compose' << 'Over'
        c << '-composite'
        c << "png:#{output.path}"
      end
      MiniMagick::Image.new(output.path, output)
    end
  end
end
