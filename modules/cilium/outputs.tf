output "release_id" {
  description = "Id of the Helm release, known once it is installed. The nodes module puts it on the node groups, which makes them wait for it."
  value       = helm_release.cilium.id
}
