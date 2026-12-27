import React, { useEffect, useRef, useState } from "react";

export interface BoardCase {
  case_id: string;
  room_code: string;
  procedure: string;
  status: 