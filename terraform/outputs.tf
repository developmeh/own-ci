# null while the box is down, and when a fleet launched nothing.
output "instance_id" {
  value = one(flatten([for f in aws_ec2_fleet.builder : f.fleet_instance_set[*].instance_ids]))
}

output "instance_type" {
  value = one(flatten([for f in aws_ec2_fleet.builder : f.fleet_instance_set[*].instance_type]))
}

output "vcpus" {
  value = one(local.vcpus)
}
