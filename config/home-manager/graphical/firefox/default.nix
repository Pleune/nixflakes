{
  lib,
  config,
  pkgs,
  ...
}:
with lib;
{
  options.nixflakes.programs.firefox.enable = mkEnableOption "Firefox";

  config = mkIf config.nixflakes.programs.firefox.enable {
    # Make Firefox the default web browser: GNOME (and xdg-settings, file
    # managers, mail clients) resolve http/https/html through
    # $XDG_CONFIG_HOME/mimeapps.list, so the mimetypes Firefox's own
    # .desktop file declares get the firefox.desktop default.
    xdg.enable = true;
    xdg.mimeApps = {
      enable = true;
      defaultApplications = {
        "text/html" = "firefox.desktop";
        "text/xml" = "firefox.desktop";
        "application/xhtml+xml" = "firefox.desktop";
        "x-scheme-handler/http" = "firefox.desktop";
        "x-scheme-handler/https" = "firefox.desktop";
        "about" = "firefox.desktop";
      };
    };

    programs.firefox = {
      enable = true;
      package = pkgs.firefox;
      configPath = ".mozilla/firefox";
      nativeMessagingHosts = [ pkgs.gnome-browser-connector ];
      policies = {
        ExtensionSettings =
          let
            latestExtensionSourceURL =
              extensionId: "https://addons.mozilla.org/firefox/downloads/latest/${extensionId}/latest.xpi";
            extension = extensionId: {
              default_area = "menupanel";
              install_url = latestExtensionSourceURL extensionId;
              installation_mode = "normal_installed";
              private_browsing = true;
            };
            extensionIds = [
              "uBlock0@raymondhill.net"
              "keepassxc-browser@keepassxc.org"
              "gdpr@cavi.au.dk"
              "{74145f27-f039-47ce-a470-a662b129930a}"
            ];
          in
          lib.genAttrs extensionIds extension;
      };
      profiles.default = {
        settings = {
          "browser.startup.homepage" = "https://oskgovus.sharepoint.us/sites/prattmiller";
          "network.negotiate-auth.trusted-uris" = ".oshkoshglobal.com";
          "network.negotiate-auth.delegation-uris" = ".oshkoshglobal.com";
          "browser.download.always_ask_before_handling_new_types" = true;
          "signon.rememberSignons" = false;
          "signon.generation.enabled" = false;
          "signon.autofillForms" = false;
          "signon.showAutoCompleteFooter" = false;
        };
      };
    };
  };
}
