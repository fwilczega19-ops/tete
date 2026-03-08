if ($PSVersionTable.PSVersion.Major -lt 7) {
    if (Get-Command pwsh.exe -ErrorAction SilentlyContinue) {
        Write-Host "Ouverture d'une nouvelle fenêtre PowerShell Core..."
        
        Start-Process pwsh.exe -ArgumentList "-NoExit", "-File `"$PSCommandPath`""
        exit
    }
    else {
        Write-Host "PowerShell Core (pwsh) non installé." -ForegroundColor Red
    }
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# ---- Paramètres ----
$threshold        = 160
$baseSpeed        = 50
$teleportDistance = 400
$tickMs           = 10

# ---- Helpers ----

function Get-AllScreensWorkArea {
    $rect = [System.Windows.Forms.Screen]::AllScreens[0].WorkingArea

    foreach ($scr in [System.Windows.Forms.Screen]::AllScreens) {
        $rect = [System.Drawing.Rectangle]::FromLTRB(
            [Math]::Min($rect.Left,   $scr.WorkingArea.Left),
            [Math]::Min($rect.Top,    $scr.WorkingArea.Top),
            [Math]::Max($rect.Right,  $scr.WorkingArea.Right),
            [Math]::Max($rect.Bottom, $scr.WorkingArea.Bottom)
        )
    }
    return $rect
}

function Get-RotatedImage {
    param(
        [System.Drawing.Image]$img,
        [float]$angle
    )

    if (-not $img) {
        return $null
    }

    $bmp = New-Object System.Drawing.Bitmap $img.Width, $img.Height
    $gfx = [System.Drawing.Graphics]::FromImage($bmp)

    $gfx.TranslateTransform($img.Width / 2, $img.Height / 2)
    $gfx.RotateTransform($angle)
    $gfx.TranslateTransform(-$img.Width / 2, -$img.Height / 2)
    $gfx.DrawImage($img, 0, 0)

    $gfx.Dispose()

    return $bmp
}

function Clamp-Within {
    param(
        [int]$x, [int]$y,
        [System.Drawing.Rectangle]$area,
        [System.Windows.Forms.Form]$frm
    )

    # Si zone invalide → centre sur l’écran principal
    if (-not $area -or $area.Width -le 0 -or $area.Height -le 0) {
        $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
        $cx = $wa.X + ($wa.Width - $frm.Width) / 2
        $cy = $wa.Y + ($wa.Height - $frm.Height) / 2
        return [System.Drawing.Point]::new([int]$cx, [int]$cy)
    }

    $nx = [Math]::Min([Math]::Max($x, $area.Left),  $area.Right  - $frm.Width)
    $ny = [Math]::Min([Math]::Max($y, $area.Top),   $area.Bottom - $frm.Height)
    return [System.Drawing.Point]::new([int]$nx, [int]$ny)
}

# ---- Form ----
$form = New-Object System.Windows.Forms.Form
$form.Text = "Attrape-moi !"
$form.Size = New-Object System.Drawing.Size(360,200)
$form.FormBorderStyle = 'FixedDialog'
$form.MaximizeBox = $false
$form.MinimizeBox = $false
$form.ControlBox = $false
$form.ShowIcon = $false
$form.TopMost = $true
$form.StartPosition = 'Manual'
$form.KeyPreview = $true

# Emoji sous forme d'image (rendu parfait + instantané)
$pic = New-Object System.Windows.Forms.PictureBox
$pic.Dock = "Fill"
$pic.SizeMode = "Zoom"
$form.Controls.Add($pic)

# --- Préchargement des images (une seule fois) ---
function Get-ImageFromUrl {
    param([string]$url)

    try {
        [Net.ServicePointManager]::SecurityProtocol = 
            [Net.SecurityProtocolType]::Tls12

        $response = Invoke-WebRequest -Uri $url -UseBasicParsing
        $ms = New-Object System.IO.MemoryStream
        $ms.Write($response.Content, 0, $response.Content.Length)
        $ms.Position = 0

        return [System.Drawing.Image]::FromStream($ms)
    }
    catch {
        return $null
    }
}

# OpenMoji (libres)
$imgRelax  = Get-ImageFromUrl "https://raw.githubusercontent.com/hfg-gmuend/openmoji/master/color/618x618/1F61C.png" # 😜
$imgWorried= Get-ImageFromUrl "https://raw.githubusercontent.com/hfg-gmuend/openmoji/master/color/618x618/1F628.png" # 😬
$imgScream = Get-ImageFromUrl "https://raw.githubusercontent.com/hfg-gmuend/openmoji/master/color/618x618/1F631.png" # 😱

# Fallback si un téléchargement échoue
if (-not $imgRelax)  { $imgRelax  = New-Object System.Drawing.Bitmap 1,1 }
if (-not $imgWorried){ $imgWorried= $imgRelax }
if (-not $imgScream) { $imgScream = $imgRelax }

# Image initiale
$pic.Image = $imgRelax
$currentBaseImage = $imgRelax

# Centrage multi‑écran
$primary = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$form.Location = [System.Drawing.Point]::new(
    $primary.X + ($primary.Width  - $form.Width)  / 2,
    $primary.Y + ($primary.Height - $form.Height) / 2
)

# --- Physique ---
$vx = 0.0
$vy = 0.0
$accelerationFactor = 10.0   # puissance d'accélération
$friction = 0.96            # amortissement (0.8–0.95)
$maxSpeed = 200              # vitesse max

$lastTeleport = [DateTime]::MinValue
$teleportCooldownMs = 400

$homePullStrength = 1.5   # force de retour
$homeFrictionBoost = 0.98

$panicDistance = 220
$maxShake = 25
$maxRotation = 45
$currentBaseImage = $imgRelax

$edgeMargin = 120
$edgePushStrength = 2.0

$playDistance = 260
$orbitStrength = 2.5

$lastMousePos = [System.Windows.Forms.Cursor]::Position
$lastMoveTime = Get-Date

# ---- Timer ----
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = $tickMs

$timer.Add_Tick({
	
	$usingHomeMode = $false
	
	# -------------------------
	# 👀 Détection immobilité souris (stable)
	# -------------------------

	$currentMouse = [System.Windows.Forms.Cursor]::Position

	$dxMouse = $currentMouse.X - $lastMousePos.X
	$dyMouse = $currentMouse.Y - $lastMousePos.Y

	$moveDist = [Math]::Sqrt(($dxMouse*$dxMouse) + ($dyMouse*$dyMouse))

	# Seuil plus large pour ignorer micro jitter
	if ($moveDist -gt 8) {
		$lastMoveTime = Get-Date
	}

	$lastMousePos = $currentMouse

	# Calcul du temps immobile réel
	$idleMs = ((Get-Date) - $lastMoveTime).TotalMilliseconds

	Write-Host "Idle:" [int]$idleMs
		
    $cursor = [System.Windows.Forms.Cursor]::Position
    $rect   = $form.Bounds

    $centerX = $rect.Left + ($rect.Width  / 2)
    $centerY = $rect.Top  + ($rect.Height / 2)

    $dx = $centerX - $cursor.X
    $dy = $centerY - $cursor.Y

    $distSq = $dx*$dx + $dy*$dy
    $dist   = [Math]::Sqrt($distSq)

    $screen = Get-AllScreensWorkArea

    # -------------------------
    # 🎭 Expressions
    # -------------------------
    $thRelax  = 35000
    $thWorry  = 9000

    if     ($distSq -gt $thRelax) { $currentBaseImage = $imgRelax }
    elseif ($distSq -gt $thWorry) { $currentBaseImage = $imgWorried }
    else                          { $currentBaseImage = $imgScream }

	# Calcul durée immobilité
	Write-Host "Idle:" $stopwatch.ElapsedMilliseconds

	# -------------------------
	# 🧠 IA
	# -------------------------

	if ($stopwatch.ElapsedMilliseconds -gt 800 -and $dist -gt 40) {

		# 👀 OBSERVATION
		if ($dist -gt 1) {
			$nx = $dx / $dist
			$ny = $dy / $dist

			$vx -= $nx * 1.5
			$vy -= $ny * 1.5
		}

	}
	elseif ($dist -lt $threshold -and $dist -gt 0.1) {

		# 😱 FUITE
		$nx = $dx / $dist
		$ny = $dy / $dist

		$intensity = 1 - ($dist / $threshold)
		$intensity = [Math]::Pow($intensity, 2)

		$vx += $nx * $accelerationFactor * $intensity
		$vy += $ny * $accelerationFactor * $intensity

	}
	elseif ($dist -lt $playDistance -and $dist -gt $threshold) {

		# 🎮 MODE JOUEUR
		$perpX = -$dy / $dist
		$perpY =  $dx / $dist

		$vx += $perpX * $orbitStrength
		$vy += $perpY * $orbitStrength

	}
	else {

		# 🧲 RETOUR CENTRE
		$usingHomeMode = $true
		$screenArea = Get-AllScreensWorkArea

		$homeX = $screenArea.Left + ($screenArea.Width / 2)
		$homeY = $screenArea.Top  + ($screenArea.Height / 2)

		$toHomeX = $homeX - $centerX
		$toHomeY = $homeY - $centerY

		$homeDist = [Math]::Sqrt($toHomeX*$toHomeX + $toHomeY*$toHomeY)

		if ($homeDist -gt 5) {

			$nxHome = $toHomeX / $homeDist
			$nyHome = $toHomeY / $homeDist

			$vx += $nxHome * $homePullStrength
			$vy += $nyHome * $homePullStrength
		}
	}

	# -------------------------
	# 🧠 Évitement des bords
	# -------------------------

	$area = Get-AllScreensWorkArea

	# Distance aux bords
	$leftDist   = $centerX - $area.Left
	$rightDist  = $area.Right - $centerX
	$topDist    = $centerY - $area.Top
	$bottomDist = $area.Bottom - $centerY

	function Apply-EdgeForce($dist, $dir) {
		if ($dist -lt $edgeMargin) {
			$ratio = 1 - ($dist / $edgeMargin)
			$ratio = [Math]::Pow($ratio, 2)
			return $dir * $edgePushStrength * $ratio
		}
		return 0
	}

	$vx += Apply-EdgeForce $leftDist  1
	$vx += Apply-EdgeForce $rightDist -1
	$vy += Apply-EdgeForce $topDist   1
	$vy += Apply-EdgeForce $bottomDist -1

	# -------------------------
	# 🧊 Friction (une seule fois)
	# -------------------------

	if ($usingHomeMode) {
		$vx *= $homeFrictionBoost
		$vy *= $homeFrictionBoost
	}
	else {
		$vx *= $friction
		$vy *= $friction
	}

	# -------------------------
	# 🚀 Limite vitesse
	# -------------------------

	$speed = [Math]::Sqrt($vx*$vx + $vy*$vy)
	if ($speed -gt $maxSpeed) {
		$vx = ($vx / $speed) * $maxSpeed
		$vy = ($vy / $speed) * $maxSpeed
	}

	$newX = $rect.Left + $vx
	$newY = $rect.Top  + $vy

	$pt = Clamp-Within -x $newX -y $newY -area $screen -frm $form

    # -------------------------
    # 😱 Téléportation panique
    # -------------------------
    $now = [DateTime]::Now
    $elapsed = ($now - $lastTeleport).TotalMilliseconds

    if ($dist -lt 40 -and $elapsed -gt $teleportCooldownMs) {

        $dirX = if ($dx -ne 0) { [Math]::Sign($dx) } else { 1 }
        $dirY = if ($dy -ne 0) { [Math]::Sign($dy) } else { 1 }

        $destX = $rect.Left + $dirX * $teleportDistance
        $destY = $rect.Top  + $dirY * $teleportDistance

        $pt = Clamp-Within -x $destX -y $destY -area $screen -frm $form

        $vx = 0
        $vy = 0
        $lastTeleport = $now
    }

    # -------------------------
    # 🌪 Tremblement + Rotation exponentiels
    # -------------------------
    $angle = 0

    if ($dist -lt $panicDistance) {

        $ratio = 1 - ($dist / $panicDistance)
        if ($ratio -lt 0) { $ratio = 0 }

        $ratio = [Math]::Pow($ratio, 4)

        # Tremblement
        $dynamicShake = [int]($maxShake * $ratio)

        if ($dynamicShake -ge 1) {

            $shakeX = Get-Random -Minimum (-$dynamicShake) -Maximum ($dynamicShake + 1)
            $shakeY = Get-Random -Minimum (-$dynamicShake) -Maximum ($dynamicShake + 1)

            $pt = [System.Drawing.Point]::new(
                [int]($pt.X + $shakeX),
                [int]($pt.Y + $shakeY)
            )
        }

        # Rotation cartoon oscillante
        $angle = [Math]::Sin([Environment]::TickCount / 35) * $maxRotation * $ratio
    }

    # -------------------------
	# 🎨 Application finale
	# -------------------------

	# Si presque pas de rotation → pas de bitmap temporaire
	if ([Math]::Abs($angle) -lt 0.1) {

		$oldImage = $pic.Image
		$pic.Image = $currentBaseImage

		if ($oldImage -and
			$oldImage -ne $imgRelax -and
			$oldImage -ne $imgWorried -and
			$oldImage -ne $imgScream) {

			$oldImage.Dispose()
		}

	}
	else {

		$newImg = Get-RotatedImage $currentBaseImage $angle

		if ($newImg) {

			$oldImage = $pic.Image
			$pic.Image = $newImg

			if ($oldImage -and
				$oldImage -ne $imgRelax -and
				$oldImage -ne $imgWorried -and
				$oldImage -ne $imgScream) {

				$oldImage.Dispose()
			}
		}
	}

	$form.Location = $pt
})

$form.Add_KeyDown({
    if ($_.KeyCode -eq 'Escape') {
        $timer.Stop()
        $form.Close()
    }
})

$form.Add_Shown({ $timer.Start() })
$form.ShowDialog()