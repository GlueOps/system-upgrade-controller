{{/*
An image reference from a values block of registry, repository, tag, digest and override.
Call with (dict "image" <block> "defaultTag" <tag or ""> "name" <values path, for messages>).
override wins; otherwise a digest pins the image, with the tag kept only if one was set.
*/}}
{{- define "system-upgrade-controller.image" -}}
{{- $i := .image -}}
{{- if $i.override -}}
{{- $override := $i.override | toString | trim -}}
{{- if regexMatch "\\s" $override -}}
{{- fail (printf "\n\n%s.override must be one image reference without spaces, got %q" .name $override) -}}
{{- end -}}
{{- $override -}}
{{- else -}}
{{- $ref := required (printf "\n\n%s.repository is empty: set it, or set %s.override to a full image reference" .name .name) $i.repository | toString -}}
{{- if $i.registry -}}
{{- $ref = printf "%s/%s" ($i.registry | toString | trimSuffix "/") $ref -}}
{{- end -}}
{{- if and $i.tag (not (kindIs "string" $i.tag)) -}}
{{- fail (printf "\n\n%s.tag must be a string: quote it, for example \"1.30\"" .name) -}}
{{- end -}}
{{- $tag := $i.tag | default "" -}}
{{- if regexMatch "[/@]" $tag -}}
{{- fail (printf "\n\n%s.tag must be a tag only, got %q: put a digest in %s.digest or a full reference in %s.override" .name $tag .name .name) -}}
{{- end -}}
{{- $digest := $i.digest | default "" | toString | trim -}}
{{- if $digest -}}
{{- if not (regexMatch "^sha256:[a-f0-9]{64}$" $digest) -}}
{{- fail (printf "\n\n%s.digest must look like sha256:<64 lowercase hex characters>, got %q" .name $digest) -}}
{{- end -}}
{{- if $tag -}}
{{- printf "%s:%s@%s" $ref $tag $digest -}}
{{- else -}}
{{- printf "%s@%s" $ref $digest -}}
{{- end -}}
{{- else -}}
{{- $tag = $tag | default .defaultTag -}}
{{- if not $tag -}}
{{- fail (printf "\n\n%s needs a tag, a digest or an override" .name) -}}
{{- end -}}
{{- printf "%s:%s" $ref $tag -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "system-upgrade-controller.controllerImage" -}}
{{- include "system-upgrade-controller.image" (dict "image" .Values.image "defaultTag" .Chart.AppVersion "name" "image") -}}
{{- end -}}

{{- define "system-upgrade-controller.kubectlImage" -}}
{{- include "system-upgrade-controller.image" (dict "image" .Values.kubectl.image "defaultTag" "" "name" "kubectl.image") -}}
{{- end -}}

{{/* serviceAccount.name, or the release's namespace when it is empty or not set. */}}
{{- define "system-upgrade-controller.serviceAccountName" -}}
{{- (.Values.serviceAccount).name | default .Release.Namespace | toString | trim -}}
{{- end -}}
