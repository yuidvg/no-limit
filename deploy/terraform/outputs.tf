output "server_ip" {
  value = aws_instance.noli.public_ip
}

output "server_dns" {
  value = "noli.plural-reality.com"
}

output "instance_id" {
  value = aws_instance.noli.id
}
