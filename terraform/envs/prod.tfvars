env                 = "prod"
vpc_cidr            = "10.1.0.0/16"
single_nat_gateway  = false
node_capacity_type  = "ON_DEMAND"
node_instance_types = ["m6i.large"]
node_min_size       = 3
node_max_size       = 6
node_desired_size   = 3
