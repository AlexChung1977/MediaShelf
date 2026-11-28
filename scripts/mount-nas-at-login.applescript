-- Add this as a Login Item so Finder mounts shares at boot.
-- System Settings → General → Login Items → Open at Login → (+) → choose this script
-- (or Export as Application from Script Editor first).
--
-- Use .local hostnames — short names often fail DNS on macOS.

set shares to {¬
	"smb://Alex-NAS.local/home", ¬
	"smb://Alex-NAS.local/video", ¬
	"smb://alex-pn40-w11.local/PN40-W11-D" ¬
}

repeat with target in shares
	try
		mount volume target
	end try
end repeat
